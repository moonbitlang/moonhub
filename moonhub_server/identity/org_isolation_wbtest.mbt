///|
async test "diverged namespace.id and organization.id never leak permissions across user and org" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let bob = active_user_by_name(pool, "bob")
    // Create a new user (carol -> user.id = 4) with personal namespace.id = 5.
    let code = @db_test.seed_registration_code(pool)
    request_registration_email(pool, "carol-reg", code, "carol@example.com")
    let mail_body = @db_test.verification_message_body(pool)
    guard mail_body.split_once("code is ") is Some((_, rest)) else {
      fail("missing verification code")
    }
    let verify_code = rest[:32].to_owned()
    ignore(
      register_user(
        pool, "carol-reg", verify_code, "carol", "Carol", "CarolPassword123",
      ),
    )
    let carol = active_user_by_name(pool, "carol")
    let carol_ns = get_team_by_name_key(pool, "carol").unwrap()
    // Now alice creates org delta: organization.id = 5 (COLLIDES with carol_ns.id!), namespace.id = 6!
    assert_true(create_team(pool, alice, "delta", "Delta"))
    let delta = get_team_by_name_key(pool, "delta").unwrap()
    assert_eq(carol_ns.kind, "personal")
    assert_eq(carol_ns.organization_id, None)
    assert_eq(delta.kind, "org")
    assert_eq(delta.organization_id, Some(carol_ns.id))
    assert_true(delta.id != delta.organization_id.unwrap())

    // Alice owns delta (org 5, ns 6), NOT carol's personal namespace (ns 5).
    assert_eq(team_role(pool, alice, delta.id), Some("owner"))
    assert_true(can_manage_team(pool, alice, delta.id))
    assert_eq(team_role(pool, alice, carol_ns.id), None)
    assert_false(can_manage_team(pool, alice, carol_ns.id))

    // Carol owns carol's personal namespace (ns 5), NOT delta (org 5, ns 6).
    assert_eq(team_role(pool, carol, carol_ns.id), Some("owner"))
    assert_true(can_manage_team(pool, carol, carol_ns.id))
    assert_eq(team_role(pool, carol, delta.id), None)
    assert_false(can_manage_team(pool, carol, delta.id))

    // Org membership, invitation, and role mutations stay strictly scoped to delta (org 5).
    assert_eq(list_team_members(pool, delta).map(m => m.name_key), ["alice"])
    let inv_id = invite_team_member(pool, alice, delta, "bob", "member")
    assert_eq(accept_team_invitation(pool, bob, inv_id), "delta")
    assert_eq(team_role(pool, bob, delta.id), Some("member"))
    assert_eq(team_role(pool, bob, carol_ns.id), None)
    assert_eq(count_team_members(pool, delta), 2L)
  })
}
