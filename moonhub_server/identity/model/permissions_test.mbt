///|
test "canonical permission sets reject repeats, unknowns and unsorted text" {
  for text in ["", "read,read", "read,", "merge,read", "admin", "git:write,ssh"] {
    assert_true(@model.TokenPermissions::parse(text) is None)
  }
  for
    text in [
      "read", "write", "execute", "merge", "ssh", "git:write", "read,write,execute,merge,ssh,git:write",
    ] {
    let set = @model.TokenPermissions::parse(text).unwrap()
    assert_eq(set.encode(), text)
    assert_true(set.allows(set.primary()))
  }
}

///|
test "SSH and git writes do not confer delegation and execute does not confer merge" {
  let keys = @model.TokenPermissions::parse("ssh,git:write").unwrap()
  assert_true(keys.allows("read"))
  assert_false(keys.allows("write"))
  assert_false(keys.can_delegate())
  let execute = @model.TokenPermissions::parse("execute").unwrap()
  assert_true(execute.allows("write"))
  assert_true(execute.allows_permission(Write))
  assert_false(execute.allows("merge"))
  assert_false(execute.allows_permission(Merge))
  assert_false(execute.allows("git:write"))
  assert_false(execute.allows("unknown"))
  assert_true(@model.Permission::parse("git:write") == Some(GitWrite))
  assert_true(@model.Permission::parse("invalid") is None)
}
