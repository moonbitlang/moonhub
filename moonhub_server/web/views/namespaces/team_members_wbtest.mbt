///|
async fn invite_and_accept(
  port : Int32,
  pool : @database.Database,
  inviter : @http.Cookie,
  recipient : String,
  team : @identity.TeamSummary,
  role : String,
) -> Unit {
  let (invited, body) = @web_testkit.http_post_path_with_cookie(
    port,
    "/\{team.name_key}/-/invitations",
    "email=\{recipient}&role=\{role}",
    inviter,
  )
  assert_eq(invited.code, 303, msg=body)
  let user = @identity.active_user_by_name(pool, recipient)
  for inv in @identity.pending_team_invitations(pool, user) {
    if inv.team_name_key == team.name_key {
      ignore(@identity.accept_team_invitation(pool, user, inv.id))
      return
    }
  }
  abort("pending invitation not found for \{recipient}")
}

///|
async fn post_member(
  port : Int32,
  cookie : @http.Cookie,
  team : @identity.TeamSummary,
  suffix : String,
  scope : String,
  extra~ : String = "",
) -> (@http.Response, String) {
  let csrf = @web_context.form_csrf_token(cookie.value, "\{scope}:\{team.id}")
  let body = if extra == "" {
    "csrf_token=\{csrf}"
  } else {
    "csrf_token=\{csrf}&\{extra}"
  }
  @web_testkit.http_post_path_with_cookie(
    port,
    "/\{team.name_key}/-/members/\{suffix}",
    body,
    cookie,
  )
}

///|
async test "team owners manage roles enforce admin boundaries and guard the last owner" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, bob, admin) => {
    let pw = "CarolPassword123"
    ignore(@db_test.seed_namespace_user(pool, @identity.hash_password(pw)))
    let carol = @web_testkit.login_test_user(port, "moonhub_invited_admin", pw)
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let alice_u = @identity.active_user_by_name(pool, "alice")
    let bob_u = @identity.active_user_by_name(pool, "bob")
    let carol_u = @identity.active_user_by_name(pool, "moonhub_invited_admin")
    let admin_u = @identity.active_user_by_name(pool, "admin")
    let role_req = (c, uid : Int64, r) => {
      post_member(
        port,
        c,
        team,
        "\{uid}/role",
        "team-member-role",
        extra="role=\{r}",
      )
    }
    let rm_req = (c, uid : Int64) => {
      post_member(port, c, team, "\{uid}/remove", "team-member-remove")
    }
    let leave_req = c => post_member(port, c, team, "leave", "team-leave")
    let get = (c, path) => @web_testkit.http_get_path_with_cookie(port, path, c)

    for name in ["bob", "moonhub_invited_admin"] {
      invite_and_accept(port, pool, alice, name, team, "member")
    }

    // Sole owner sees disabled Leave team with visible inline guidance and confirm popovers for removals.
    let (page, body) = get(alice, "/workshop?tab=members")
    assert_eq(page.code, 200)
    assert_true(body.contains(">owner<"))
    assert_true(
      body.contains(
        "disabled=\"\" aria-describedby=\"team-sole-owner-hint\">Leave team",
      ),
    )
    assert_true(
      body.contains(
        "id=\"team-sole-owner-hint\" class=\"member-sole-owner-note\">You are the only owner of this team. Promote another member to owner before leaving.",
      ),
    )
    assert_true(body.contains("data-change-guard=\"\""))
    assert_true(body.contains("data-initial-value=\"member\""))
    assert_true(body.contains(">Confirm remove<"))
    assert_true(body.contains("/workshop/-/members/\{bob_u.id.0}/role"))
    assert_true(body.contains("/workshop/-/members/\{bob_u.id.0}/remove"))
    assert_true(!body.contains("/workshop/-/members/\{alice_u.id.0}/role"))
    assert_true(!body.contains("/workshop/-/members/\{alice_u.id.0}/remove"))

    // Sole owner cannot demote, remove, or leave.
    let (r, b) = role_req(alice, alice_u.id.0, "admin")
    assert_eq(r.code, 400)
    assert_true(b.contains("An organization must keep at least one owner."))
    let (r, b) = rm_req(alice, alice_u.id.0)
    assert_eq(r.code, 400)
    assert_true(b.contains("An organization must keep at least one owner."))
    let (r, b) = leave_req(alice)
    assert_eq(r.code, 400)
    assert_true(b.contains("Promote another member to owner before leaving."))
    assert_eq(@identity.team_role(pool, alice_u, team.id), Some("owner"))

    // Regular member sees Leave team confirmation popover, no sole-owner note or management forms, and gets 403 on mutations.
    let (r, b) = get(bob, "/workshop?tab=members")
    assert_eq(r.code, 200)
    assert_true(b.contains("/workshop/-/members/leave"))
    assert_true(b.contains(">Confirm leave<"))
    assert_true(!b.contains("id=\"team-sole-owner-hint\""))
    assert_true(!b.contains("/workshop/-/members/\{carol_u.id.0}/role"))
    assert_true(!b.contains("/workshop/-/members/\{carol_u.id.0}/remove"))
    assert_eq(role_req(bob, carol_u.id.0, "admin").0.code, 403)
    assert_eq(rm_req(bob, carol_u.id.0).0.code, 403)

    // Owner promotes bob to admin.
    let (r, _) = role_req(alice, bob_u.id.0, "admin")
    assert_eq(r.code, 303)
    assert_eq(
      r.headers.get("location"),
      Some("/workshop?tab=members&notice=role-updated"),
    )
    assert_eq(@identity.team_role(pool, bob_u, team.id), Some("admin"))
    assert_true(
      get(alice, "/workshop?tab=members&notice=role-updated").1.contains(
        "Member role updated.",
      ),
    )

    // Admin sees member/admin controls without owner escalation or owner controls.
    let (_, b) = get(bob, "/workshop?tab=members")
    assert_true(!b.contains("value=\"owner\""))
    assert_true(!b.contains("/workshop/-/members/\{alice_u.id.0}/role"))
    assert_true(!b.contains("/workshop/-/members/\{alice_u.id.0}/remove"))
    assert_true(b.contains("/workshop/-/members/\{carol_u.id.0}/role"))

    // Admin toggles carol member <-> admin, blocked from owner escalation/demotion/removal.
    for role in ["admin", "member"] {
      assert_eq(role_req(bob, carol_u.id.0, role).0.code, 303)
      assert_eq(@identity.team_role(pool, carol_u, team.id), Some(role))
    }
    for
      (uid, role) in [
        (carol_u.id.0, "owner"),
        (bob_u.id.0, "owner"),
        (alice_u.id.0, "admin"),
      ] {
      assert_eq(role_req(bob, uid, role).0.code, 403)
    }
    assert_eq(rm_req(bob, alice_u.id.0).0.code, 403)

    // Admin removes member carol.
    let (r, _) = rm_req(bob, carol_u.id.0)
    assert_eq(r.code, 303)
    assert_eq(
      r.headers.get("location"),
      Some("/workshop?tab=members&notice=member-removed"),
    )
    assert_true(@identity.team_role(pool, carol_u, team.id) is None)
    assert_eq(get(carol, "/workshop?tab=members").0.code, 403)
    assert_eq(get(carol, "/workshop?tab=invitations").0.code, 403)
    let (carol_public, carol_public_body) = get(carol, "/workshop")
    assert_eq(carol_public.code, 200)
    assert_true(!carol_public_body.contains(">Members<"))
    assert_true(!carol_public_body.contains(">Invitations<"))
    assert_true(
      get(bob, "/workshop?tab=members&notice=member-removed").1.contains(
        "Member removed.",
      ),
    )

    // Invalid role and missing target return 400 and 404.
    let (r, b) = role_req(alice, bob_u.id.0, "superuser")
    assert_eq(r.code, 400)
    assert_true(b.contains("invalid role"))
    assert_eq(role_req(alice, 999999L, "admin").0.code, 404)
    assert_eq(rm_req(alice, 999999L).0.code, 404)

    // Owner promotes bob to owner; site admin can demote/remove bob but respects last-owner guard.
    assert_eq(role_req(alice, bob_u.id.0, "owner").0.code, 303)
    assert_eq(role_req(admin, bob_u.id.0, "member").0.code, 303)
    assert_eq(rm_req(admin, bob_u.id.0).0.code, 303)
    assert_true(@identity.team_role(pool, bob_u, team.id) is None)
    assert_eq(role_req(admin, alice_u.id.0, "admin").0.code, 400)
    assert_true(@identity.team_role(pool, admin_u, team.id) is None)
    assert_eq(leave_req(admin).0.code, 403)
  })
}

///|
async test "leaving or removing a member immediately revokes team and private repository access" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, bob, _) => {
    ignore(@db_test.seed_org_repositories(pool))
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let alice_u = @identity.active_user_by_name(pool, "alice")
    let bob_u = @identity.active_user_by_name(pool, "bob")
    let get = (c, path) => @web_testkit.http_get_path_with_cookie(port, path, c)
    let leave = c => post_member(port, c, team, "leave", "team-leave")

    invite_and_accept(port, pool, alice, "bob", team, "member")
    let (r, b) = get(bob, "/workshop")
    assert_eq(r.code, 200)
    assert_true(b.contains("/workshop/org-private"))
    assert_eq(get(bob, "/workshop/org-private/issues").0.code, 200)

    // Voluntary leave revokes team and private repo access immediately.
    let (left, _) = leave(bob)
    assert_eq(left.code, 303)
    assert_eq(left.headers.get("location"), Some("/-/teams?notice=left"))
    let (_, tb) = get(bob, "/-/teams?notice=left")
    assert_true(tb.contains("You left the team."))
    assert_true(!tb.contains("href=\"/workshop\""))
    let (bob_public, bob_public_body) = get(bob, "/workshop")
    assert_eq(bob_public.code, 200)
    assert_true(bob_public_body.contains("/workshop/org-public"))
    assert_true(!bob_public_body.contains("/workshop/org-private"))
    assert_true(!bob_public_body.contains(">Members<"))
    assert_true(!bob_public_body.contains(">Invitations<"))
    assert_eq(get(bob, "/workshop?tab=members").0.code, 403)
    assert_eq(get(bob, "/workshop?tab=invitations").0.code, 403)
    assert_eq(get(bob, "/workshop/org-private/issues").0.code, 404)
    assert_eq(leave(bob).0.code, 403)

    // Promote bob to owner so alice can leave, then bob re-invites and removes alice.
    invite_and_accept(port, pool, alice, "bob", team, "admin")
    assert_eq(
      post_member(
        port,
        alice,
        team,
        "\{bob_u.id.0}/role",
        "team-member-role",
        extra="role=owner",
      ).0.code,
      303,
    )
    let (alice_left, _) = leave(alice)
    assert_eq(alice_left.code, 303)
    assert_eq(alice_left.headers.get("location"), Some("/-/teams?notice=left"))
    let (alice_left_public, alice_left_body) = get(alice, "/workshop")
    assert_eq(alice_left_public.code, 200)
    assert_true(alice_left_body.contains("/workshop/org-public"))
    assert_true(!alice_left_body.contains("/workshop/org-private"))
    assert_true(!alice_left_body.contains(">Members<"))
    assert_eq(get(alice, "/workshop?tab=members").0.code, 403)
    assert_eq(get(alice, "/workshop?tab=invitations").0.code, 403)
    assert_eq(get(alice, "/workshop/org-private/issues").0.code, 404)
    assert_eq(leave(bob).0.code, 400)

    invite_and_accept(port, pool, bob, "alice", team, "member")
    assert_eq(get(alice, "/workshop/org-private/issues").0.code, 200)
    assert_eq(
      post_member(
        port,
        bob,
        team,
        "\{alice_u.id.0}/remove",
        "team-member-remove",
      ).0.code,
      303,
    )
    let (alice_removed_public, alice_removed_body) = get(alice, "/workshop")
    assert_eq(alice_removed_public.code, 200)
    assert_true(alice_removed_body.contains("/workshop/org-public"))
    assert_true(!alice_removed_body.contains("/workshop/org-private"))
    assert_true(!alice_removed_body.contains(">Members<"))
    assert_eq(get(alice, "/workshop?tab=members").0.code, 403)
    assert_eq(get(alice, "/workshop?tab=invitations").0.code, 403)
    assert_eq(get(alice, "/workshop/org-private/issues").0.code, 404)
  })
}

///|
async test "member management enforces csrf rejects personal namespaces and serializes concurrent owner leaves" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, bob, _) => {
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
      let (resp, _) = @web_testkit.http_post_path_with_cookie(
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
        post_member(port, bob, team, suffix, scope, extra~).0.code,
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
        post_member(port, alice, personal, suffix, scope, extra~).0.code,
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
    invite_and_accept(port, pool, alice, "bob", team, "admin")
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
