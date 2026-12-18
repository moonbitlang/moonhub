///|
test "intersected permissions never exceed either input" {
  let sets : Array[JobPermissions] = []
  for contents in [ContentsPermission::Denied, SourceOnly, Read, Write] {
    for flags in 0..<16 {
      let p : JobPermissions = {
        contents,
        actions_read: flags.land(1) != 0,
        pull_requests_write: flags.land(2) != 0,
        checks_write: flags.land(4) != 0,
        id_token_write: flags.land(8) != 0,
      }
      let restored : JobPermissions = @json.from_json(ToJson::to_json(p))
      assert_true(restored == p)
      sets.push(p)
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
