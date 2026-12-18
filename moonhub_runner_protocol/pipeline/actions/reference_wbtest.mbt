///|
test "decode action references without empty repository or revision sentinels" {
  assert_true(
    parse_reference("./tools/build") is Local(ActionPath("tools/build")),
  )
  assert_true(
    parse_reference("docker://alpine:3") is Docker(ContainerImage("alpine:3")),
  )
  assert_true(
    parse_reference("org/repo@v1")
    is GitHub(RepositoryPath("org/repo"), None, GitRevision("v1")),
  )
  assert_true(
    parse_reference("org/repo/sub/path@v1")
    is GitHub(
      RepositoryPath("org/repo"),
      Some(ActionPath("sub/path")),
      GitRevision("v1"),
    ),
  )
  for
    invalid in ["org/repo/../action@v1", "./../action", "org/repo", "docker://"] {
    try {
      ignore(parse_reference(invalid))
      fail("accepted invalid action reference")
    } catch {
      InvalidAction(_) => ()
      err => raise err
    }
  }
}
