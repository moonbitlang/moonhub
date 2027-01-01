///|
fn[T : @json.FromJson] decode(value : Json) -> T? {
  Some(@json.from_json(value)) catch {
    _ => None
  }
}

///|
test "decimal strings retain precision and enforce each range" {
  for
    value in (
      [0, 1, true, null, "", "01", "-1", "+1", "1.0", "9223372036854775808"] :
      Array[Json]) {
    assert_true((decode(value) : @v1.ResourceId?) is None)
    assert_true((decode(value) : @v1.Count?) is None)
  }
  let maximum : Json = "9223372036854775807"
  let id : @v1.ResourceId = @json.from_json(maximum)
  assert_true(ToJson::to_json(id) == maximum)
  let zero : Json = "0"
  assert_true((decode(zero) : @v1.Version?) is None)
  assert_true((decode(zero) : @v1.EditVersion?) is None)
  assert_true((decode(zero) : @v1.DiscussionStateVersion?) is None)
  assert_true((decode(zero) : @v1.WriteVersion?) is Some(_))
  assert_true((decode(zero) : @v1.Cursor?) is Some(_))
  assert_true((decode(zero) : @v1.Page?) is None)
  assert_true((decode("100000") : @v1.Page?) is Some(_))
  assert_true((decode("100001") : @v1.Page?) is None)
}

///|
test "assignee patches distinguish missing, null and positive id" {
  let fields : Map[String, Json] = Map([])
  let missing : @core.Patch[@v1.ResourceId] = @core.Patch::read(
    fields, "assignee",
  )
  assert_true(missing is Unchanged)
  fields["assignee"] = Json::null()
  let clear : @core.Patch[@v1.ResourceId] = @core.Patch::read(
    fields, "assignee",
  )
  assert_true(clear is Clear)
  fields["assignee"] = Json("42")
  let assigned : @core.Patch[@v1.ResourceId] = @core.Patch::read(
    fields, "assignee",
  )
  assert_true(assigned is Set(_))
  missing.write(fields, "assignee")
  assert_false(fields.contains("assignee"))
  clear.write(fields, "assignee")
  assert_true(fields.get("assignee") is Some(Null))
  assigned.write(fields, "assignee")
  assert_true(fields.get("assignee") is Some(String("42")))
}

///|
test "CI state requires a conclusion key and allows only run conclusions" {
  for
    value in (
      [
        { "status": "queued", "conclusion": null },
        { "status": "running", "conclusion": null },
        { "status": "completed", "conclusion": "lost" },
      ] : Array[Json]) {
    let state : @v1.RunState = @json.from_json(value)
    assert_true(ToJson::to_json(state) == value)
  }
  for
    value in (
      [
        { "status": "queued" },
        { "status": "running", "conclusion": "success" },
        { "status": "queued", "conclusion": "" },
        { "status": "completed", "conclusion": null },
        { "status": "completed", "conclusion": "skipped" },
        { "status": "completed", "conclusion": false },
      ] : Array[Json]) {
    assert_true((decode(value) : @v1.RunState?) is None)
  }
}

///|
test "issue fixtures require nullable keys and allow extensions" {
  let fields : Map[String, Json] = {
    "number": "12",
    "status": "open",
    "title": "Fix",
    "description": "",
    "updated_at": "2026-12-16T08:00:00Z",
    "author": { "id": "1", "display_name": "A" },
    "assignee": null,
    "edit_version": "3",
  }
  let original = Json::object(fields)
  let issue : @v1.IssueResponse = @json.from_json(original)
  assert_true(ToJson::to_json(issue) == original)
  for key in fields.keys() {
    let copy = fields.copy()
    copy.remove(key)
    assert_true((decode(Json::object(copy)) : @v1.IssueResponse?) is None)
    copy[key] = Json::boolean(false)
    assert_true((decode(Json::object(copy)) : @v1.IssueResponse?) is None)
  }
  fields["extra"] = Json::boolean(true)
  fields["assignee"] = { "id": "42", "display_name": "B" }
  assert_true((decode(original) : @v1.IssueResponse?) is Some(_))
}

///|
test "MR creation omits optional link and uses a JSON boolean" {
  let fixture : Json = {
    "source": "feature",
    "target": "main",
    "title": "MR",
    "description": "",
    "draft": true,
  }
  let request : @v1.CreateMergeRequest = @json.from_json(fixture)
  assert_true(ToJson::to_json(request) == fixture)
  guard fixture is Object(fields) else { fail("object") }
  fields["issue"] = Json("2")
  assert_true((decode(fixture) : @v1.CreateMergeRequest?) is Some(_))
  fields["draft"] = Json("true")
  assert_true((decode(fixture) : @v1.CreateMergeRequest?) is None)
}

///|
test "Git object ids require full lowercase hashes" {
  for length in [39, 40, 41, 63, 64, 65] {
    let hash = Json::string("a".repeat(length))
    assert_eq(
      (decode(hash) : @v1.CommitId?) is Some(_),
      length == 40 || length == 64,
    )
  }
  assert_true((decode(Json::string("A".repeat(40))) : @v1.GitObjectId?) is None)
}

///|
test "merge job, metadata and linked issue fields are independent" {
  let fields : Map[String, Json] = {
    "number": "12",
    "title": "Merge",
    "description": "Closes #8",
    "author": { "id": "8", "display_name": "Alice" },
    "status": "open",
    "head": { "ref": "topic", "sha": null },
    "base": { "ref": "main", "sha": null },
    "merge_base_sha": null,
    "comparison_state": "pending",
    "check_generation": "1",
    "draft": false,
    "edit_version": "7",
    "linked_issue_number": "3",
    "closing_issue_numbers": ["8"],
    "merged_sha": null,
    "merge_status": null,
    "merge_error": null,
  }
  let value = Json::object(fields)
  let mr : @v1.MergeRequestResponse = @json.from_json(value)
  assert_true(ToJson::to_json(mr) == value)
  for key in fields.keys() {
    let copy = fields.copy()
    copy.remove(key)
    assert_true(
      (decode(Json::object(copy)) : @v1.MergeRequestResponse?) is None,
    )
    copy[key] = Json::number(42)
    assert_true(
      (decode(Json::object(copy)) : @v1.MergeRequestResponse?) is None,
    )
  }
  assert_true(mr.merged_by is None)
  fields["merged_by"] = Json::null()
  let unknown : @v1.MergeRequestResponse = @json.from_json(value)
  assert_true(unknown.merged_by is Some(Nullable(None)))
  assert_eq(ToJson::to_json(unknown), value)
  for
    invalid in (
      [true, "Alice", 1, {}, { "id": "1" }, { "id": 1, "display_name": "Bob" }] :
      Array[Json]) {
    fields["merged_by"] = invalid
    assert_true((decode(value) : @v1.MergeRequestResponse?) is None)
  }
  fields["merged_by"] = { "id": "2", "display_name": "Bob" }
  fields["check_generation"] = Json("4")
  fields["merge_status"] = Json("pending")
  fields["future"] = Json::boolean(true)
  let queued : @v1.MergeRequestResponse = @json.from_json(value)
  assert_true(queued.merge_status.0 is Some(Pending) && queued.status is Open)
  fields["merged_sha"] = Json::string("b".repeat(40))
  fields["status"] = Json("merged")
  fields["merge_status"] = Json("succeeded")
  let merged : @v1.MergeRequestResponse = @json.from_json(value)
  guard merged.merged_by is Some(Nullable(Some(actor))) else {
    fail("missing merger")
  }
  assert_eq(actor.id.0, 2L)
  assert_eq(actor.display_name, "Bob")
  fields["merge_status"] = Json("")
  assert_true((decode(value) : @v1.MergeRequestResponse?) is None)
  assert_true((decode({ "version": "0" }) : @v1.MergeRequestAction?) is None)
}

///|
test "job attempt identity and tolerated failures" {
  let job : Json = {
    "key": "build",
    "status": "completed",
    "conclusion": "success",
    "actual_conclusion": "failure",
    "attempt_id": "32",
    "reused_from": "7",
  }
  let result : @v1.JobResponse = @json.from_json(job)
  assert_true(ToJson::to_json(result) == job)
  guard job is Object(fields) else { fail("object") }
  fields.remove("attempt_id")
  fields["attempt"] = Json("32")
  assert_true((decode(job) : @v1.JobResponse?) is None)
}

///|
test "branch checks retain structured names and reject ambiguous selectors" {
  for
    item in (
      [
        { "kind": "workflow", "workflow": "ci.yml" },
        { "kind": "job", "workflow": "ci.yml", "name": "build" },
        { "kind": "check", "workflow": "ci.yml", "name": "lint" },
        { "kind": "status", "app": "ci-bot", "name": "external-build" },
      ] : Array[Json]) {
    let check : @v1.RequiredCheck = @json.from_json(item)
    assert_true(ToJson::to_json(check) == item)
  }
  assert_eq(
    @v1.RequiredCheck::Status("ci-bot", "external-build").selector(),
    "app::ci-bot::external-build",
  )
  for
    item in (
      [
        "ci.yml",
        { "kind": "job", "workflow": "ci.yml" },
        { "kind": "workflow", "workflow": "x::job::y" },
        { "kind": "unknown", "workflow": "ci.yml", "name": "x" },
        { "kind": "status", "app": "ci-bot" },
        { "kind": "status", "app": "bad::app", "name": "build" },
        {
          "kind": "status",
          "workflow": "ci.yml",
          "app": "ci-bot",
          "name": "build",
        },
      ] : Array[Json]) {
    assert_true((decode(item) : @v1.RequiredCheck?) is None)
  }
}

///|
test "queue entries expose active states only" {
  for value in ["queued", "pending", "checking"] {
    let state = @v1.QueueState::parse(value)
    assert_eq(ToJson::to_json(state), Json::string(value))
    assert_eq(decode(Json::string(value)), Some(state))
  }
  for value in ["obsolete", "merged", "failed", ""] {
    assert_true((decode(Json::string(value)) : @v1.QueueState?) is None)
  }
}
