///|
test "credential output exposes only the documented public fields" {
  let secret : Json = {
    "name": "N",
    "branch": "main",
    "workflow": "build",
    "version": "1",
    "created_at": "a",
    "updated_at": "b",
    "value": "hidden",
  }
  let expected : Json = {
    "name": "N",
    "branch": "main",
    "workflow": "build",
    "version": "1",
    "created_at": "a",
    "updated_at": "b",
  }
  assert_eq(OutputPolicy::Secret(secret).prepare(), expected)
  assert_eq(
    OutputPolicy::SecretList({ "items": [secret], "extra": "hidden" }).prepare(),
    { "items": [expected] },
  )
  assert_eq(
    OutputPolicy::SecretDeleted({ "ok": true, "token": "hidden" }).prepare(),
    { "ok": true },
  )
}

///|
test "MR output keeps flat public fields and drops credentials at every level" {
  let raw : Json = {
    "number": "12",
    "title": "Example",
    "description": "",
    "status": "open",
    "author": { "id": "1", "display_name": "Alice", "private_key": "hidden" },
    "edit_version": "1",
    "comparison_state": "pending",
    "check_generation": "1",
    "merge_base_sha": null,
    "draft": false,
    "head": { "ref": "topic", "sha": null },
    "base": { "ref": "main", "sha": null },
    "merged_sha": null,
    "merge_status": null,
    "merge_error": null,
    "linked_issue_number": null,
    "closing_issue_numbers": ["2"],
    "token": "hidden",
    "secret": "hidden",
  }
  let url = "https://example.org/alice/demo/merge-requests/12"
  let result = CreatedMergeRequest::{ mr: decode_response(raw), url, }
  let output = ToJson::to_json(result)
  assert_true(
    output
    is {
      "number": "12",
      "url": String(link),
      "merged_sha": Null,
      "author": { "display_name": "Alice", .. },
      "closing_issue_numbers": ["2"],
      ..
    } &&
    link == url,
  )
  assert_false(output.stringify().contains("hidden"))
  assert_false(raw is { "url": _, .. })
  assert_eq(mr_line(result.mr), "12\topen\tExample")
  guard raw is Object(fields) else { fail("expected MR") }
  fields["status"] = Json("merged")
  fields["merged_by"] = Json::null()
  assert_eq(mr_line(decode_response(raw)), "12\tmerged\tExample")
  fields["merged_by"] = { "display_name": "Bob", "id": "2" }
  assert_eq(
    mr_line(decode_response(raw)),
    "12\tmerged\tExample\tMerged by Bob (ID 2)",
  )
  assert_eq(
    ToJson::to_json(CheckoutResult::{
      number: "12",
      branch: "topic",
      sha: "abc",
    }),
    { "number": "12", "branch": "topic", "sha": "abc" },
  )
}

///|
test "CLI errors omit absent status and encode HTTP status as a number" {
  assert_eq(cli_error("invalid_input", "bad input", None), {
    "error": { "code": "invalid_input", "message": "bad input" },
  })
  assert_eq(cli_error("invalid_input", "bad input", Some(422)), {
    "error": { "code": "invalid_input", "message": "bad input", "status": 422 },
  })
}
