///|
test "ref snapshots omit unrelated event fields" {
  let push = push_event("org/repo", "refs/heads/main", "old", "new")
  assert_eq(Json::object(push), {
    "repository": { "full_name": "org/repo" },
    "ref": "refs/heads/main",
    "before": "old",
    "after": "new",
  })
  for published in [false, true] {
    let release : @repository.PublishedRelease = {
      tag_name: "v1",
      target_commitish: "main",
      draft: false,
      prerelease: published,
    }
    let snapshot = release_event(
      "org/repo",
      "refs/tags/v1",
      release,
      published~,
    )
    assert_eq(Json::object(snapshot), {
      "repository": { "full_name": "org/repo" },
      "ref": "refs/tags/v1",
      "action": if published {
        Json::string("published")
      } else {
        Json::string("released")
      },
      "release": ToJson::to_json(release),
    })
  }
}
