///|
test "pagination never converts the extra row" {
  for n in [0, 49, 50, 51] {
    let result = page(Array::makei(n, i => i), i => {
      assert_true(i < 50)
      i
    })
    assert_eq(result.items.length(), Int32::min(50, n))
    assert_eq(result.has_more, n > 50)
  }
}

///|
test "previews truncate at a Unicode scalar boundary" {
  let limit = "😀".repeat(512)
  assert_eq(excerpt(limit + "a", true), limit)
  assert_eq(excerpt(limit + "a", false), limit + "a")
}
