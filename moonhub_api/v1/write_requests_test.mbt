///|
/// Compare without printing payloads on failure.
fn[T : @v1.WriteRequest] round_trip_request(
  full : Json,
  minimal : Json,
) -> T raise {
  guard full is Object(fields) else { fail("expected object") }
  let allowed = T::fields()
  assert_true(
    fields.length() == allowed.length() &&
    allowed.iter().all(key => fields.contains(key)),
  )
  let input : T = @v1.decode_request(full)
  assert_true(ToJson::to_json(input) == full)
  let other : T = @v1.decode_request(minimal)
  assert_true(ToJson::to_json(other) == minimal)
  fields["unknown"] = Json::null()
  assert_true((decode_write(full) : T?) is None)
  input
}

///|
fn[T : @v1.WriteRequest] decode_write(value : Json) -> T? {
  Some(@v1.decode_request(value)) catch {
    _ => None
  }
}

///|
test "strict write field sets and canonical wire examples" {
  let _ : @v1.EmptyRequest = round_trip_request({}, {})
  let _ : @v1.VersionRequest = round_trip_request({ "version": "1" }, {
    "version": "2",
  })
  let _ : @v1.CreateMirror = round_trip_request(
    {
      "url": "u",
      "branch": null,
      "active": false,
      "prune": false,
      "force_push": true,
    },
    { "url": "u" },
  )
  let _ : @v1.EditMirror = round_trip_request(
    {
      "version": "1",
      "url": "u",
      "branch": "main",
      "active": false,
      "force_push": false,
      "prune": true,
    },
    { "version": "1", "branch": null },
  )
  let _ : @v1.ConfirmMirrorHost = round_trip_request(
    { "version": "1", "challenge": "a" },
    { "version": "2", "challenge": "b" },
  )
  let _ : @v1.SetVariable = round_trip_request(
    { "version": "0", "value": "" },
    { "version": "1", "value": "x" },
  )
  let _ : @v1.SetSecret = round_trip_request(
    { "version": "0", "branch": "main", "workflow": "ci", "value": "fixture" },
    { "version": "1", "branch": "main", "workflow": "ci" },
  )
  let _ : @v1.CreateRelease = round_trip_request(
    {
      "tag": "v1",
      "target": "HEAD",
      "title": "v1",
      "body": "",
      "draft": false,
      "prerelease": true,
      "latest": false,
    },
    { "tag": "v1" },
  )
  let _ : @v1.PublishRelease = round_trip_request({ "latest": false }, {})
  let _ : @v1.CreateWebhook = round_trip_request(
    { "url": "u", "events": ["push"], "active": false, "secret": "fixture" },
    { "url": "u", "events": [] },
  )
  let _ : @v1.EditWebhook = round_trip_request(
    {
      "version": "1",
      "url": "u",
      "events": ["push"],
      "active": false,
      "secret": "",
    },
    { "version": "2", "url": "u", "events": [] },
  )
  let _ : @v1.AddSshKey = round_trip_request(
    { "title": "t", "public_key": "k" },
    { "title": "t", "public_key": "k" },
  )
  let _ : @v1.CreateRepositoryToken = round_trip_request(
    { "name": "n", "permission": "read", "minutes": "1440" },
    { "name": "n", "permission": "write", "minutes": "1" },
  )
  let _ : @v1.RerunRun = round_trip_request({ "failed_only": false }, {})
}

///|
test "write requests reject invalid versions, missing values and explicit nulls" {
  for version in ["0", "01", "-1", "9223372036854775808"] {
    assert_true(
      (decode_write({ "version": version }) : @v1.VersionRequest?) is None,
    )
    assert_true(
      (
        decode_write({ "version": version, "url": "u", "events": [] }) :
        @v1.EditWebhook?)
      is None,
    )
  }
  for minutes in ["0", "01", "1441", "9223372036854775808"] {
    assert_true(
      (
        decode_write({ "name": "n", "minutes": minutes, "permission": "read" }) :
        @v1.CreateRepositoryToken?)
      is None,
    )
  }
  assert_true(
    (
      decode_write({ "name": "n", "minutes": "1", "permission": "admin" }) :
      @v1.CreateRepositoryToken?)
    is None,
  )
  assert_true(
    (
      decode_write({ "url": "u", "version": "1", "events": [] }) :
      @v1.CreateWebhook?)
    is None,
  )
  assert_true(
    (decode_write({ "url": "u", "events": [] }) : @v1.EditWebhook?) is None,
  )
  assert_true((decode_write({ "version": "1" }) : @v1.EditMirror?) is None)
  assert_true((decode_write({ "branch": "main" }) : @v1.CreateMirror?) is None)
  assert_true(
    (decode_write({ "version": "1" }) : @v1.ConfirmMirrorHost?) is None,
  )
  assert_true(
    (decode_write({ "version": "00", "value": "" }) : @v1.SetVariable?) is None,
  )
  assert_true(
    (
      decode_write({ "version": "0", "branch": "main", "workflow": "ci" }) :
      @v1.SetSecret?)
    is None,
  )
  assert_true((decode_write({ "title": "t" }) : @v1.AddSshKey?) is None)
  assert_true((decode_write({}) : @v1.CreateRelease?) is None)
  assert_true((decode_write({ "latest": null }) : @v1.PublishRelease?) is None)
  for value in ([null, "", 1] : Array[Json]) {
    assert_true(
      (
        decode_write({
          "version": "1",
          "branch": "main",
          "workflow": "ci",
          "value": value,
        }) : @v1.SetSecret?)
      is None,
    )
    assert_true(
      (decode_write({ "failed_only": value }) : @v1.RerunRun?) is None,
    )
  }
}

///|
test "pipeline writes preserve optional fields and reject extensions" {
  let _ : @v1.SetDependencyGrant = round_trip_request(
    {
      "kind": "action",
      "target": "a/b",
      "ref": "main",
      "credential": null,
      "version": "1",
      "delete": true,
    },
    { "kind": "action", "target": "a/b", "ref": "main", "version": "0" },
  )
  let _ : @v1.SetEnvironment = round_trip_request(
    { "environment_id": "1", "version": "2", "reviewers": ["3"] },
    { "version": "0", "reviewers": [] },
  )
  let _ : @v1.DeleteEnvironment = round_trip_request(
    { "environment_id": "2", "version": "3" },
    { "environment_id": "1", "version": "1" },
  )
  let _ : @v1.SetEnvironmentValue = round_trip_request(
    { "environment_id": "1", "version": "0", "value": "x" },
    { "environment_id": "1", "version": "1", "value": null },
  )
  let _ : @v1.DeploymentReviewRequest = round_trip_request(
    { "environment_id": "2", "policy_version": "3", "decision": "approve" },
    { "environment_id": "1", "policy_version": "1", "decision": "reject" },
  )
  let _ : @v1.RepositoryDispatch = round_trip_request(
    {
      "event_type": "build",
      "client_payload": { "custom": true },
      "request_id": "id",
    },
    { "event_type": "build" },
  )
  let _ : @v1.SetSchedule = round_trip_request({ "enabled": true }, {})
}

///|
test "environment reviewer numbers normalize only within the safe range" {
  let env : @v1.SetEnvironment = @v1.decode_request({
    "version": "0",
    "reviewers": [1, 9007199254740991, "9223372036854775807"],
  })
  assert_true(
    ToJson::to_json(env) ==
    {
      "version": "0",
      "reviewers": ["1", "9007199254740991", "9223372036854775807"],
    },
  )
  for
    id in (
      [null, 0, -1, 1.5, 9007199254740992, "01", "9223372036854775808", true] :
      Array[Json]) {
    assert_true(
      (decode_write({ "version": "0", "reviewers": [id] }) : @v1.SetEnvironment?)
      is None,
    )
  }
  for
    body in (
      [
        { "version": "1", "reviewers": [] },
        { "version": "0", "environment_id": null, "reviewers": [] },
        { "version": "0" },
        { "version": "-1", "reviewers": [] },
      ] : Array[Json]) {
    assert_true((decode_write(body) : @v1.SetEnvironment?) is None)
  }
}

///|
test "pipeline writes reject invalid field types and versions" {
  assert_true(
    (
      decode_write({ "environment_id": "1", "version": "0" }) :
      @v1.SetEnvironmentValue?)
    is None,
  )
  assert_true(
    (
      decode_write({ "environment_id": "1", "version": "0" }) :
      @v1.DeleteEnvironment?)
    is None,
  )
  assert_true(
    (
      decode_write({
        "environment_id": "1",
        "policy_version": "0",
        "decision": "approve",
      }) : @v1.DeploymentReviewRequest?)
    is None,
  )
  for value in ([null, 1, []] : Array[Json]) {
    assert_true((decode_write({ "enabled": value }) : @v1.SetSchedule?) is None)
    assert_true(
      (
        decode_write({ "event_type": "build", "client_payload": value }) :
        @v1.RepositoryDispatch?)
      is None,
    )
    assert_true(
      (
        decode_write({ "event_type": "build", "request_id": value }) :
        @v1.RepositoryDispatch?)
      is None,
    )
    assert_true(
      (
        decode_write({
          "kind": "action",
          "target": "a/b",
          "ref": "main",
          "version": "0",
          "delete": value,
        }) : @v1.SetDependencyGrant?)
      is None,
    )
  }
}

///|
test "MR code actions pin SHAs and reject legacy versions even alongside new fields" {
  let sha = Json::string("a".repeat(40))
  let base = Json::string("b".repeat(40))
  let merge : Map[String, Json] = {
    "sha": sha,
    "target": "main",
    "merge_base_sha": base,
    "check_generation": "2",
    "edit_version": "3",
  }
  let review : Map[String, Json] = {
    "commit_id": sha,
    "target": "main",
    "merge_base_sha": base,
    "check_generation": "2",
    "decision": "approved",
  }
  for
    (fields, accepts) in [
      (
        merge,
        value => (decode_write(value) : @v1.MergeRequestAction?) is Some(_),
      ),
      (review, value => (decode_write(value) : @v1.ReviewRequest?) is Some(_)),
    ] {
    assert_true(accepts(Json::object(fields)))
    for key, _ in fields {
      let missing = fields.copy()
      missing.remove(key)
      assert_false(accepts(Json::object(missing)), msg=key)
    }
    for key in ["version", "check_generation", "edit_version"] {
      let invalid = fields.copy()
      invalid[key] = if key == "version" {
        Json::string("9")
      } else {
        Json::number(2)
      }
      assert_false(accepts(Json::object(invalid)), msg=key)
    }
  }
  assert_true(
    (decode_write({ "body": "hello" }) : @v1.MergeComment?) is Some(_),
  )
  assert_true(
    (decode_write({ "version": "1", "body": "hello" }) : @v1.MergeComment?)
    is None,
  )
  assert_true(
    (
      decode_write({ "sha": sha, "target": "main", "check_generation": "2" }) :
      @v1.ApproveChecks?)
    is Some(_),
  )
  assert_true(
    (decode_write({ "sha": sha, "target": "main" }) : @v1.ApproveChecks?)
    is None,
  )
}
