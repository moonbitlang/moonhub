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
