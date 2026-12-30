///|
test "decode unavailable document" {
  let wire =
    #|{"protocol":"moonhub-diff/1","engine":"fixture","comparison_id":"abc","document_id":"doc","document":null,"error":"unavailable","options":{"mode":"line","ignore_comments":false,"ignore_tests":false},"file":{"id":"f","status":"M","old_path":"a","new_path":"a","old_mode":"1","new_mode":"1","old_blob":"a","new_blob":"b"}}
  let raw = @json.parse(wire)
  let result : @moonhub_diff_protocol.FileDiff = @json.from_json(raw)
  assert_eq(result.to_json(), raw)
  assert_eq(result.error, Some("unavailable"))
  assert_eq(result.retryable, None)
  for retryable in [true, false] {
    let updated = { ..result, retryable: Some(retryable), }
    let decoded : @moonhub_diff_protocol.FileDiff = @json.from_json(
      updated.to_json(),
    )
    assert_eq(decoded.retryable, Some(retryable))
    assert_true(
      decoded.to_json()
      is { "document": Null, "error": String("unavailable"), .. },
    )
  }
}

///|
test "only default context is omitted from the wire" {
  let defaults = @moonhub_diff_protocol.Options::new().to_json()
  let wire =
    #|{"mode":"lexical","ignore_comments":true,"ignore_tests":true}
  assert_eq(defaults, @json.parse(wire))
  assert_eq(
    @moonhub_diff_protocol.Options::new(context_lines=3).to_json(),
    defaults,
  )
  for n in [0, 20000] {
    let options = @moonhub_diff_protocol.Options::new(context_lines=n)
    let decoded : @moonhub_diff_protocol.Options = @json.from_json(
      options.to_json(),
    )
    assert_eq(decoded.context_lines, Some(n))
  }
}
