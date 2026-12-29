///|
test "semantic order anchors removals to matches even when declarations move" {
  let m = "matched"
  let d = "deleted"
  let a = "inserted"
  assert_eq(
    @moonhub_diff_protocol.semantic_display_order([m, m, m, a], [0, 1, 2], [
      3, 0, 1, 2,
    ]),
    [3, 0, 1, 2],
  )
  assert_eq(
    @moonhub_diff_protocol.semantic_display_order(
      [m, d, m, m, a],
      [0, 1, 2, 3],
      [2, 0, 4, 3],
    ),
    [2, 0, 1, 4, 3],
  )
  assert_eq(
    @moonhub_diff_protocol.semantic_display_order(
      [d, d, m, d, d, a],
      [0, 1, 2, 3, 4],
      [5, 2],
    ),
    [5, 0, 1, 2, 3, 4],
  )
  assert_eq(
    @moonhub_diff_protocol.semantic_display_order([a, d, d, a], [1, 2], [0, 3]),
    [1, 2, 0, 3],
  )
  assert_eq(
    @moonhub_diff_protocol.semantic_display_order([m, m], [0, 1], [1, 0]),
    [1, 0],
  )
  for order in [[1], [1, 1], [1, -1], [2, 0]] {
    assert_eq(
      @moonhub_diff_protocol.semantic_display_order([m, m], [0, 1], order),
      [0, 1],
    )
    assert_eq(
      @moonhub_diff_protocol.semantic_display_order([m, m], order, [1, 0]),
      [0, 1],
    )
  }
}
