///|
test "repository identities preserve the Git suffix in the actual name" {
  assert_eq(parse_repo_name("alice/docs.git").path(), "alice/docs.git")
  assert_eq(
    parse_transport_repo("/alice/docs.git.git").path(),
    "alice/docs.git",
  )
  assert_eq(parse_transport_repo("/alice/docs.git").path(), "alice/docs")
}

///|
test "assets and the route separator are reserved repository owners" {
  assert_true(valid_repo_owner("alice"))
  assert_true(!valid_repo_owner(PUBLIC_ASSETS_OWNER))
  assert_true(!valid_repo_owner(RESERVED_PATH_SEGMENT))
  assert_true(valid_repo_name("alice"))
  assert_true(!valid_repo_name(RESERVED_PATH_SEGMENT))
}

///|
test "system namespace policy rejects every compatibility collision and preserves ordinary repo names" {
  for owner in ["-", "assets", "api", "twirp"] {
    assert_true(reserved_namespace(owner))
    assert_false(valid_name_key(owner))
    assert_false(valid_repo_owner(owner))
  }
  for
    path in [
      "api/v3", "api/graphql", "twirp/github.actions.results.api.v1.ArtifactService",
      "twirp/github.actions.results.api.v1.CacheService", "assets/demo", "-/demo",
    ] {
    let rejected = try {
      ignore(parse_repo_name(path[:]))
      false
    } catch {
      BadRequest(message~) => message.contains("reserved")
      err => raise err
    }
    assert_true(rejected, msg=path)
  }
  for
    name in [
      "api", "twirp", "v3", "graphql", "assets", "github.actions.results.api.v1.ArtifactService",
    ] {
    assert_true(valid_repo_name(name))
    assert_eq(parse_repo_name(("alice/" + name)[:]).name, name)
  }
}
