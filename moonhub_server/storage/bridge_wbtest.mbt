///|
test "bridge requests preserve numeric upload size and decimal read and part sizes" {
  let store = resolve(
    "{\"type\":\"s3\",\"bucket\":\"demo\",\"region\":\"us-east-1\",\"prefix\":\"old\"}",
    legacy_root="",
  )
  let header : BridgeHeader = {
    version: 1,
    operation: "verify",
    location: store.descriptor,
    request: Verify,
  }
  assert_true(
    ToJson::to_json(header)
    is {
      "request": Object(empty),
      "location": { "type": "s3", "prefix": "old", .. },
      ..
    } &&
    empty.is_empty(),
  )
  assert_eq(
    ToJson::to_json((Put({ key: "a/b", size: 42, }) : BridgeRequest)),
    ({ "key": "a/b", "size": 42 } : Json),
  )
  assert_eq(
    ToJson::to_json((Read({ key: "a/b", size: "42", }) : BridgeRequest)),
    ({ "key": "a/b", "size": "42" } : Json),
  )
  let request : BridgeRequest = Compose({
    key: "a/c",
    parts: [{ key: "a/b", size: "42", digest: "d", }],
  })
  assert_true(
    ToJson::to_json(request)
    is {
      "parts": Array([{ "size": "42", "digest": "d", "key": "a/b", .. }]),
      ..
    },
  )
}
