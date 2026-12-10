///|
async test "reserved account and namespace admission fails before creating resources" {
  @test_support.with_ssh_test_db(pool => {
    let actor = active_user_by_name(pool, "alice")
    for name in ["api", "twirp", "assets", "-"] {
      let team_rejected = try {
        ignore(create_team(pool, actor, name, name))
        false
      } catch {
        @domain.BadRequest(message~) => message.contains("reserved")
        err => raise err
      }
      assert_true(team_rejected)
      let registration_rejected = try {
        ignore(
          register_user(
            pool, "browser", "verification", name, name, "Password123456",
          ),
        )
        false
      } catch {
        @domain.BadRequest(message~) => message.contains("reserved")
        err => raise err
      }
      assert_true(registration_rejected)
      let root_rejected = try {
        ensure_root_invitation(pool, {
          name_key: name,
          initial_password: "Password123456",
        })
        false
      } catch {
        @domain.BadRequest(message~) => message.contains("reserved")
        err => raise err
      }
      assert_true(root_rejected)
      pool.with_client(client => {
        for table in ["team", "\"user\"", "invitation"] {
          assert_eq(
            (
              client
              .query_one(
                "SELECT count(*) n FROM " + table + " WHERE name_key=?",
                params=[name],
              )
              .get_name("n") : Int64),
            0L,
          )
        }
      })
    }
    assert_true(create_team(pool, actor, "api-tools", "API tools"))
  })
}

///|
async test "legacy reserved invitation acceptance is atomic" {
  @test_support.with_ssh_test_db(pool => {
    pool.with_client(client => {
      ignore(
        client.execute(
          "INSERT INTO invitation (id, kind, email, name_key, display_name, password_hash, is_site_admin, expires_at) VALUES (90, 'root', 'api@localhost', 'api', 'API', 'test', 1, '2999-01-01')",
        ),
      )
    })
    let rejected = try {
      ignore(
        accept_invitation(
          pool,
          {
            id: 90L,
            name_key: "api",
            display_name: "API",
            requires_registration_code: false,
          },
          "Password123456",
        ),
      )
      false
    } catch {
      @domain.BadRequest(message~) => message.contains("reserved")
      err => raise err
    }
    assert_true(rejected)
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one("SELECT count(*) n FROM \"user\" WHERE name_key='api'")
          .get_name("n") : Int64),
        0L,
      )
      assert_eq(
        (
          client
          .query_one("SELECT count(*) n FROM team WHERE name_key='api'")
          .get_name("n") : Int64),
        0L,
      )
      assert_true(
        client
        .query_one("SELECT invited_user_id FROM invitation WHERE id=90")
        .get_name("invited_user_id")
        is (None : Int64?),
      )
    })
  })
}
