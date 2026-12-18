///|
test "completion replay bytes omit empty outputs and sort nonempty entries" {
  let request : @protocol.CompleteRequest = {
    version: 1,
    conclusion: "success",
    last_log_sequence: "4",
    outputs: {},
  }
  assert_eq(
    ToJson::to_json(CompletionIdentity::new(request)).stringify(),
    "{\"version\":1,\"conclusion\":\"success\",\"last_log_sequence\":\"4\"}",
  )
  request.outputs["z"] = "last"
  request.outputs["a"] = "first"
  assert_eq(
    ToJson::to_json(CompletionIdentity::new(request)).stringify(),
    "{\"version\":1,\"conclusion\":\"success\",\"last_log_sequence\":\"4\",\"outputs\":[[\"a\",\"first\"],[\"z\",\"last\"]]}",
  )
}
