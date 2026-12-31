///|
test "valid_workflow_path enforces directory, extension, length, and character rules" {
  assert_true(valid_workflow_path(".github/workflows/ci.yml"))
  assert_true(valid_workflow_path(".github/workflows/_build-1.2.yaml"))
  assert_false(valid_workflow_path(".github/workflows/.yml"))
  assert_false(valid_workflow_path(".github/workflows/-bad.yml"))
  assert_false(valid_workflow_path(".github/workflows/a/b.yml"))
  assert_false(valid_workflow_path(".github/workflows/ci.json"))
  assert_false(valid_workflow_path("workflows/ci.yml"))
  let long_name = String::make(225, 'a') + ".yml"
  assert_false(valid_workflow_path(".github/workflows/" + long_name))
}

///|
test "shared pagination constants stay consistent" {
  assert_eq(MAX_PAGE, 100000L)
  assert_eq(MAX_PER_PAGE, 100L)
  assert_eq(DEFAULT_PER_PAGE, 30L)
  assert_eq(FIXED_PAGE_SIZE, 50L)
}
