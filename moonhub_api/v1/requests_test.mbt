///|
test "issue edits round trip omission, clear and assignment" {
  for
    value in (
      [
        { "edit_version": "1" },
        { "edit_version": "1", "assignee": null, "description": "" },
        { "edit_version": "1", "assignee": "4" },
      ] : Array[Json]) {
    let edit : @v1.EditIssue = @json.from_json(value)
    assert_true(ToJson::to_json(edit) == value)
  }
  for
    bad in (
      [
        {},
        { "edit_version": "0" },
        { "edit_version": "1", "assignee": 0 },
        { "edit_version": "1", "description": null },
      ] : Array[Json]) {
    assert_true((decode(bad) : @v1.EditIssue?) is None)
  }
}

///|
test "create and review defaults accept omission and reject invalid fields" {
  let repo : @v1.CreateRepositoryRequest = @json.from_json({
    "owner": "org",
    "name": "demo",
  })
  assert_true(repo.visibility is None)
  let mr : @v1.CreateMergeRequest = @json.from_json({
    "title": "t",
    "source": "s",
    "target": "main",
  })
  assert_true(mr.description is None && mr.draft is None)
  let review : @v1.ReviewRequest = @json.from_json({
    "commit_id": "a".repeat(40),
    "merge_base_sha": "b".repeat(40),
    "target": "main",
    "check_generation": "2",
    "decision": "approved",
  })
  assert_true(review.body is None)
  assert_true(
    (decode({ "version": "1", "decision": "approve" }) : @v1.ReviewRequest?)
    is None,
  )
  assert_true(
    (decode({ "version": "0", "decision": "approved" }) : @v1.ReviewRequest?)
    is None,
  )
  assert_true(
    (
      decode({ "discussion": "2", "state_version": "0" }) :
      @v1.ChangeDiscussionState?)
    is None,
  )
}

///|
test "queue updates distinguish omission, disabling, and mixed integer options" {
  let fields : Map[String, Json] = {
    "required_approvals": "1",
    "allow_self_approval": false,
    "required_checks": [
      { "kind": "job", "workflow": "ci.yml", "name": "build" },
    ],
  }
  let rule : @v1.SetBranchProtection = @json.from_json(Json::object(fields))
  assert_true(rule.merge_queue is None)
  assert_eq(rule.required_checks[0].selector(), "ci.yml::job::build")
  fields["merge_queue"] = Json::null()
  let clear : @v1.SetBranchProtection = @json.from_json(Json::object(fields))
  assert_true(clear.merge_queue is Some(Nullable(None)))
  assert_true(ToJson::to_json(clear) == Json::object(fields))
  fields["merge_queue"] = { "minimum_batch": 2, "maximum_batch": "5" }
  let enabled : @v1.SetBranchProtection = @json.from_json(Json::object(fields))
  let again : @v1.SetBranchProtection = @json.from_json(
    ToJson::to_json(enabled),
  )
  guard again.merge_queue is Some(Nullable(Some(options))) else {
    fail("missing options")
  }
  assert_eq(options.minimum_batch.unwrap().0, 2L)
  assert_eq(options.maximum_batch.unwrap().0, 5L)
  for invalid in ([0, -1, 1.5, "0", "1.5", null] : Array[Json]) {
    fields["merge_queue"] = { "minimum_batch": invalid }
    assert_true(
      (decode(Json::object(fields)) : @v1.SetBranchProtection?) is None,
    )
  }
}
