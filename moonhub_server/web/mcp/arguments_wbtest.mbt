///|
test "decimal_max_pattern derives exact bounded decimal regexes" {
  assert_eq(
    decimal_max_pattern(@domain.max_page, allow_zero=false),
    "^([1-9][0-9]{0,4}|100000)$",
  )
  assert_eq(
    decimal_max_pattern(@diff_protocol.line_limit.to_int64(), allow_zero=true),
    "^(0|[1-9][0-9]{0,3}|1[0-9]{4}|20000)$",
  )
  assert_eq(
    decimal_max_pattern(3542L, allow_zero=true),
    "^(0|[1-9][0-9]{0,2}|[1-2][0-9]{3}|3[0-4][0-9]{2}|35[0-3][0-9]|354[0-1]|3542)$",
  )
  assert_eq(
    decimal_max_pattern(25L, allow_zero=false),
    "^([1-9]|1[0-9]|2[0-4]|25)$",
  )
}
