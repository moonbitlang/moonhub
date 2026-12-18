///|
test "OIDC permission inheritance replacement and strict decoding are explicit" {
  assert_false(parse(basic_workflow).jobs[0].permissions.allows(IdTokenWrite))
  let granted = "permissions: {contents: read, id-token: write}\n" +
    basic_workflow
  assert_true(parse(granted).jobs[0].permissions.allows(IdTokenWrite))
  assert_true(parse(granted).jobs[0].permissions.allows(Source))
  let replaced = parse(granted + "\n    permissions: {contents: read}").jobs[0]
  assert_false(replaced.permissions.allows(IdTokenWrite))
  assert_true(replaced.permissions.allows(Source))
  let only_oidc = parse(basic_workflow + "\n    permissions: {id-token: write}").jobs[0]
  assert_true(only_oidc.permissions.allows(IdTokenWrite))
  assert_false(only_oidc.permissions.allows(Source))
  assert_false(
    parse(granted + "\n    permissions: {id-token: none}").jobs[0].permissions.allows(
      IdTokenWrite,
    ),
  )
  for value in ["read", "true", "'${{ true }}'"] {
    expect_invalid(
      "permissions: {id-token: " + value + "}\n" + basic_workflow,
      "id-token",
    )
  }
  let snapshot = ToJson::to_json(only_oidc)
  guard snapshot is { "permissions": Object(fields), .. } else {
    fail("permissions")
  }
  fields.remove("id_token_write")
  assert_true(
    (Some((@json.from_json(snapshot) : Job)) catch { _ => None }) is None,
  )
  for name in ["ACTIONS_ID_TOKEN_REQUEST_TOKEN", "actions_id_token_request_url"] {
    expect_invalid(
      basic_workflow + "\n    env: {" + name + ": spoof}",
      "reserved",
    )
  }
}
