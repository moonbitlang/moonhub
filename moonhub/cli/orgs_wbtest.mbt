///|
test "org and collaborator commands parse and enforce required arguments" {
  let org_create = command().parse(argv=[
    "org", "create", "acme", "--display-name", "Acme Corp",
  ])
  let (group, sub) = org_create.subcommand.unwrap()
  assert_eq(group, "org")
  let (action, action_matches) = sub.subcommand.unwrap()
  assert_eq(action, "create")
  assert_eq(option(action_matches, "org"), Some("acme"))
  assert_eq(option(action_matches, "display-name"), Some("Acme Corp"))
  let collab_set = command().parse(argv=[
    "collaborator", "set", "bob", "--role", "maintain", "-R", "acme/app",
  ])
  let (cg, cs) = collab_set.subcommand.unwrap()
  assert_eq(cg, "collaborator")
  let (ca, cm) = cs.subcommand.unwrap()
  assert_eq(ca, "set")
  assert_eq(option(cm, "username"), Some("bob"))
  assert_eq(option(cm, "role"), Some("maintain"))
  assert_eq(explicit_repo(cm).unwrap().path(), "acme/app")
  for
    bad in [
      ["org", "create", "acme"],
      ["org", "delete", "acme"],
      ["org", "member-role", "acme", "bob"],
      ["org", "secret-delete", "acme", "TOKEN"],
      ["org", "webhook-redeliver", "acme", "1"],
      ["collaborator", "set", "bob"],
      ["collaborator", "remove"],
    ] {
    assert_true(
      command().parse_outcome(argv=bad) is Failed(_),
      msg=bad.join(" "),
    )
  }
}
