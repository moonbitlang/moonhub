///|
async test "reserved account and namespace admission fails before creating resources" {
  @db_test.with_ssh_test_db(pool => {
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
      for table in ["team", "\"user\"", "invitation"] {
        assert_eq((@db_test.namespace_count(pool, table, name) : Int64), 0L)
      }
    }
    assert_true(create_team(pool, actor, "api-tools", "API tools"))
  })
}

///|
async test "legacy reserved invitation acceptance is atomic" {
  @db_test.with_ssh_test_db(pool => {
    ignore(@db_test.seed_reserved_invitation(pool))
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
    assert_eq((@db_test.api_user_count(pool) : Int64), 0L)
    assert_eq((@db_test.api_team_count(pool) : Int64), 0L)
    assert_true(@db_test.invited_user_id(pool) is (None : Int64?))
  })
}
