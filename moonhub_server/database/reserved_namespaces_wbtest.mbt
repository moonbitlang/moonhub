///|
async test "existing conflicting namespaces and pending identities stop upgrades without deleting data" {
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@test_support.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.with_client(client => {
      client.batch_execute(
        (
          #|INSERT INTO team (name_key, display_name, kind) VALUES ('api', 'API', 'org'), ('twirp', 'RPC', 'org');
          #|INSERT INTO repository (team_id, name) SELECT id, 'v3' FROM team WHERE name_key='api';
          #|INSERT INTO repository (team_id, name) SELECT id, 'graphql' FROM team WHERE name_key='api';
          #|INSERT INTO repository (team_id, name) SELECT id, 'github.actions.results.api.v1.ArtifactService' FROM team WHERE name_key='twirp';
          #|INSERT INTO repository (team_id, name) SELECT id, 'github.actions.results.api.v1.CacheService' FROM team WHERE name_key='twirp';
        ),
      )
    })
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
    pool.with_client(client => {
      assert_eq(
        (
          client.query_one("SELECT count(*) n FROM repository").get_name("n") :
          Int64),
        4L,
      )
      ignore(
        client.execute("UPDATE team SET name_key='rest' WHERE name_key='api'"),
      )
      ignore(
        client.execute("UPDATE team SET name_key='rpc' WHERE name_key='twirp'"),
      )
    })
    initialize_db(pool)
    pool.with_client(client => {
      ignore(
        client.execute(
          "INSERT INTO invitation (kind, email, name_key, display_name, password_hash, is_site_admin, expires_at) VALUES ('root', 'api@localhost', 'api', 'API', 'test', 1, '2999-01-01')",
        ),
      )
    })
    let rejected = try {
      initialize_db(pool)
      false
    } catch {
      @domain.BadRequest(message~) => message.contains("api")
      err => raise err
    }
    assert_true(rejected)
    pool.with_client(client => {
      ignore(client.execute("UPDATE invitation SET status='revoked'"))
    })
    initialize_db(pool)
  })
}

///|
async test "conflicts are rejected before migrating the previous release schema" {
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@test_support.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.with_client(client => {
      @test_support.revert_pipeline_scheduling_schema(client)
      client.batch_execute(
        (
          #|ALTER TABLE access_token ADD COLUMN last_used_at TEXT; UPDATE moonhub_schema SET version=76;
          #|INSERT INTO team (name_key, display_name, kind) VALUES ('api', 'API', 'org');
          #|INSERT INTO repository (team_id, name) SELECT id, 'v3' FROM team WHERE name_key='api';
        ),
      )
    })
    let rejected = try {
      initialize_db(pool)
      false
    } catch {
      @domain.BadRequest(message~) =>
        message.contains("reserved namespace conflicts: api")
      err => raise err
    }
    assert_true(rejected)
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one("SELECT version FROM moonhub_schema")
          .get_name("version") : Int64),
        76L,
      )
      assert_eq(
        (
          client.query_one("SELECT count(*) n FROM repository").get_name("n") :
          Int64),
        1L,
      )
    })
  })
}
