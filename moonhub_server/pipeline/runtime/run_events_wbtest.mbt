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

///|
test "trigger identity determines the only applicable context and secret policy" {
  assert_true(
    (Some((MergeCheckId::new(0L) : MergeCheckId)) catch { _ => None }) is None,
  )
  let check = RunTrigger::MergeCheck(
    MergeCheckId::new(1L),
    head="feature",
    base="main",
  )
  let mr = check.context("alice/demo", "a".repeat(40))
  assert_eq(mr.event_name, "pull_request")
  assert_eq(mr.head_ref, "feature")
  assert_eq(mr.base_ref, "main")
  assert_true(mr.release_tag is None && mr.inputs.is_empty())
  for name in ["pull_request", "merge_group", "release", "unknown"] {
    try require_secret_event(Some({ ..mr, event_name: name, })) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("untrusted event acquired credentials")
    }
  }
  let release = RunTrigger::Release(
    RefEventId::new(2L),
    {
      tag_name: "v1",
      target_commitish: "main",
      draft: false,
      prerelease: false,
    },
    Published,
  )
  let published = release.context("alice/demo", "a".repeat(40))
  assert_eq(published.release_tag, Some("v1"))
  assert_eq(
    published.event.unwrap().get("ref"),
    Some(Json::string("refs/tags/v1")),
  )
}
