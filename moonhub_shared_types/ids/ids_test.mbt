///|
test "typed identifiers use checked canonical decimals" {
  let run : @ids.RunId = @ids.RunId::new(7L)
  assert_eq(ToJson::to_json(run), Json("7"))
  let decoded : @ids.RunId = @json.from_json(ToJson::to_json(run))
  assert_true(decoded == run)
  for
    value in [
      Json("0"),
      Json("-1"),
      Json("01"),
      Json("+1"),
      Json("9223372036854775808"),
      Json(1),
    ] {
    try ignore((@json.from_json(value) : @ids.AttemptId)) catch {
      @json.JsonDecodeError(_) => ()
    } noraise {
      _ => fail("accepted invalid identifier")
    }
  }
}

///|
test "versions and IDs preserve full-width positive decimals" {
  let value : @ids.IssueEditVersion = @json.from_json(
    Json("9223372036854775807"),
  )
  assert_eq(value.0, 9223372036854775807L)
  assert_eq(ToJson::to_json(value), Json("9223372036854775807"))
  let zero : @ids.MergeEditVersion? = Some(@ids.MergeEditVersion::new(0L)) catch {
    _ => None
  }
  assert_true(zero is None)
}
