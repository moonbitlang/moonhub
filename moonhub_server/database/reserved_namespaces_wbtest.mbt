///|
async test "existing conflicting namespaces and pending identities stop upgrades without deleting data" {
  let insert_team_sql =
    // language = SQL
    #|INSERT INTO team (name_key, display_name, kind)
    #|VALUES ('api', 'API', 'org'),
    #|  ('twirp', 'RPC', 'org');
    #|
    #|INSERT INTO repository (team_id, name)
    #|SELECT id, 'v3'
    #|FROM team
    #|WHERE name_key = 'api';
    #|
    #|INSERT INTO repository (team_id, name)
    #|SELECT id, 'graphql'
    #|FROM team
    #|WHERE name_key = 'api';
    #|
    #|INSERT INTO repository (team_id, name)
    #|SELECT id, 'github.actions.results.api.v1.ArtifactService'
    #|FROM team
    #|WHERE name_key = 'twirp';
    #|
    #|INSERT INTO repository (team_id, name)
    #|SELECT id, 'github.actions.results.api.v1.CacheService'
    #|FROM team
    #|WHERE name_key = 'twirp';
  let select_repository_sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM repository
  let rename_api_team_sql =
    // language = SQL
    #|UPDATE team
    #|SET name_key = 'rest'
    #|WHERE name_key = 'api'
  let rename_twirp_team_sql =
    // language = SQL
    #|UPDATE team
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
