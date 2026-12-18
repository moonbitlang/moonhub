///|
test "intersected permissions never exceed either input" {
  let sets : Array[JobPermissions] = []
  for source in [false, true] {
    for oidc in [false, true] {
      for mask in -1..<33 {
        let permissions = JobPermissions::decode(
          contents_read=source,
          id_token_write=oidc,
          api_permissions=mask,
        )
        if permissions is Some(p) {
          assert_eq(p.api_mask(), mask)
          assert_eq(p.allows(Source), source)
          assert_eq(p.allows(IdTokenWrite), oidc)
          sets.push(p)
        }
      }
    }
  }
  assert_eq(sets.length(), 64)
  for left in sets {
    for right in sets {
      let granted = left.intersect(right)
      for
        permission in [
          JobPermission::Source,
          ContentsRead,
          ContentsWrite,
          ActionsRead,
          PullRequestsWrite,
          ChecksWrite,
          IdTokenWrite,
        ] {
        assert_eq(
          granted.allows(permission),
          left.allows(permission) && right.allows(permission),
        )
      }
    }
  }
}
