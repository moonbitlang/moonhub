///|
test "GitHub action subpaths are scalar strings and root paths are explicit null" {
  for
    (source, path) in [
      ("actions/checkout@v5", Json::null()),
      ("actions/cache/restore@v4", Json::string("restore")),
      ("org/repo/sub/path@v1", Json::string("sub/path")),
    ] {
    let reference = parse_reference(source)
    let wire = ToJson::to_json(reference)
    guard wire is Object(fields) else { fail("expected an action reference") }
    assert_eq(fields.get("path"), Some(path))
    let restored : ActionReference = @json.from_json(
      @json.parse(wire.stringify()),
    )
    assert_true(restored == reference)
  }
  let invalid : Json = {
    "kind": "github",
    "repository": "actions/cache",
    "path": ["restore"],
    "revision": "v4",
  }
  assert_true(
    (Some((@json.from_json(invalid) : ActionReference)) catch { _ => None })
    is None,
  )
}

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
