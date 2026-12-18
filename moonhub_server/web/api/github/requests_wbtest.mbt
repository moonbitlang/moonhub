///|
test "release creates and edits preserve GitHub defaults and exact string flags" {
  let create = ReleaseCreate::decode({ "tag_name": "v1" })
  assert_eq(create.name, "v1")
  assert_eq(create.target_commitish, "HEAD")
  assert_eq(create.body, "")
  assert_false(create.draft || create.prerelease)
  assert_true(create.make_latest)
  let edit = ReleaseEdit::decode(Map([]))
  assert_true(edit.name is None && edit.draft is None)
  assert_false(edit.make_latest)
  for
    value in [
      Json("true"),
      Json("false"),
      Json(true),
      Json(false),
      Json::null(),
    ] {
    let fields = { "tag_name": Json("v1"), "make_latest": value }
    assert_eq(ReleaseCreate::decode(fields).make_latest, value != Json("false"))
    assert_eq(ReleaseEdit::decode(fields).make_latest, value == Json("true"))
  }
  try ReleaseCreate::decode({ "tag_name": "v1", "draft": Json::null() }) catch {
    @domain.BadRequest(message~) =>
      assert_eq(message, "boolean field required: draft")
    err => raise err
  } noraise {
    _ => fail("null draft accepted")
  }
  try ReleaseEdit::decode({ "body": Json::null() }) catch {
    @domain.BadRequest(message~) => assert_eq(message, "string required")
    err => raise err
  } noraise {
    _ => fail("null body accepted")
  }
}

///|
test "check writes distinguish unknown output keys, missing strings and explicit null" {
  for
    (value, expected) in [
      (Json::null(), "check output must be an object"),
      (({ "annotations": [] } : Json), "unsupported check output field"),
      (Json({ "title": "ok" }), "string field required: summary"),
      (
        ({ "title": "ok", "summary": "", "text": Json::null() } : Json),
        "check field must be a string",
      ),
    ] {
    try check_write({ "output": value }) catch {
      @domain.BadRequest(message~) => assert_eq(message, expected)
      err => raise err
    } noraise {
      _ => fail("invalid check output accepted")
    }
  }
  let write = check_write({ "output": { "title": "ok", "summary": "passed" } })
  assert_eq(write.output.unwrap().text, None)
}
