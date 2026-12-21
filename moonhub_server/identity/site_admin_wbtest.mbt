///|
async test "site administrator grants require a live administrator account" {
  @db_test.with_ssh_test_db(pool => {
    let admin = active_user_by_name(pool, "admin")
    let bob = active_user_by_name(pool, "bob")
    for mutation in ["demote_admin", "disable_admin"] {
      pool.with_client(client => {
        let _ = @db_test.invalidate_admin(client, mutation)
      })
      try grant_site_admin(pool, admin, bob.id) catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("a former administrator could still grant access")
      }
      assert_true(!active_user_by_name(pool, "bob").is_site_admin)
    }
  })
}
