///|
test "decode unavailable document" {
  let wire =
    #|{"protocol":"moonhub-diff/1","engine":"fixture","comparison_id":"abc","document_id":"doc","document":null,"error":"unavailable","options":{"mode":"line","ignore_comments":false,"ignore_tests":false},"file":{"id":"f","status":"M","old_path":"a","new_path":"a","old_mode":"1","new_mode":"1","old_blob":"a","new_blob":"b"}}
  let raw = @json.parse(wire)
  let result : @protocol.FileDiff = @json.from_json(raw)
  assert_eq(result.to_json(), raw)
  assert_eq(result.error, Some("unavailable"))
}
