///|
async test "member management enforces csrf rejects personal namespaces and serializes concurrent owner leaves" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let personal = @identity.get_team_by_name_key(pool, "alice").unwrap()
    let alice_u = @identity.active_user_by_name(pool, "alice")
    let bob_u = @identity.active_user_by_name(pool, "bob")

    // Missing or wrong-scope CSRF tokens return 403 on all member routes.
    let bad = @web_context.form_csrf_token(alice.value, "wrong:\{team.id}")
    for
      (path, body) in [
        ("/workshop/-/members/\{bob_u.id.0}/role", "role=admin"),
        (
          "/workshop/-/members/\{bob_u.id.0}/role",
          "csrf_token=\{bad}&role=admin",
        ),
        ("/workshop/-/members/\{bob_u.id.0}/remove", ""),
        ("/workshop/-/members/\{bob_u.id.0}/remove", "csrf_token=\{bad}"),
        ("/workshop/-/members/leave", ""),
        ("/workshop/-/members/leave", "csrf_token=\{bad}"),
      ] {
      let (resp, _) = @http_test.http_post_path_with_cookie(
        port, path, body, alice,
      )
      assert_eq(resp.code, 403, msg=path)
    }

    // Outsider gets 403 even with valid CSRF and invalid member ids.
    for
      (suffix, scope, extra) in [
        ("\{alice_u.id.0}/role", "team-member-role", "role=member"),
        ("0/role", "team-member-role", "role=member"),
        ("\{alice_u.id.0}/remove", "team-member-remove", ""),
        ("leave", "team-leave", ""),
      ] {
      assert_eq(
        @web_testkit.post_member(port, bob, team, suffix, scope, extra~).0.code,
        403,
        msg=suffix,
      )
    }

    // Personal namespaces are rejected at HTTP (404) and service (BadRequest) layers.
    for
      (suffix, scope, extra) in [
        ("\{alice_u.id.0}/role", "team-member-role", "role=member"),
        ("\{alice_u.id.0}/remove", "team-member-remove", ""),
        ("leave", "team-leave", ""),
      ] {
      assert_eq(
        @web_testkit.post_member(port, alice, personal, suffix, scope, extra~).0.code,
        404,
        msg=suffix,
      )
    }
    let mut rejected = 0
    for
      op in [
        async fn() {
          @identity.update_team_member_role(
            pool,
            alice_u,
            personal,
            alice_u.id,
            "member",
          )
        },
        async fn() {
          @identity.remove_team_member(pool, alice_u, personal, alice_u.id)
        },
        async fn() { @identity.leave_team(pool, alice_u, personal) },
      ] {
      op() catch {
        @domain.BadRequest(_) => rejected += 1
        err => raise err
      }
    }
    assert_eq(rejected, 3)

    // Two owners racing to leave concurrently must leave exactly one owner.
    @web_testkit.invite_and_accept(port, pool, alice, "bob", team, "admin")
    @identity.update_team_member_role(pool, alice_u, team, bob_u.id, "owner")
    let mut succeeded = 0
    let mut blocked = 0
    @async.with_task_group(group => {
      for owner in [alice_u, bob_u] {
        group.spawn_bg(() => {
          try {
            @identity.leave_team(pool, owner, team)
            succeeded += 1
          } catch {
            @domain.BadRequest(_) => blocked += 1
            err => raise err
          }
        })
      }
    })
    assert_eq(succeeded, 1)
    assert_eq(blocked, 1)
    let remaining = @identity.list_team_members(pool, team)
    assert_eq(remaining.length(), 1)
    assert_eq(remaining[0].role, "owner")
  })
}
