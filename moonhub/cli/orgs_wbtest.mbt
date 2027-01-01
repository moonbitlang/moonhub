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
      ["org", "team-create", "acme", "compiler"],
      ["org", "team-repo-set", "acme", "compiler", "demo"],
      ["collaborator", "set", "bob"],
      ["collaborator", "remove"],
    ] {
    assert_true(
      command().parse_outcome(argv=bad) is Failed(_),
      msg=bad.join(" "),
    )
  }
  let org_edit = command().parse(argv=[
    "org", "edit", "acme", "--default-repo-permission", "none",
  ])
  let (_, edit_sub) = org_edit.subcommand.unwrap()
  let (edit_action, edit_m) = edit_sub.subcommand.unwrap()
  assert_eq(edit_action, "edit")
  assert_eq(option(edit_m, "default-repo-permission"), Some("none"))
  let secret_policy = command().parse(argv=[
    "org", "secret-set", "acme", "DEPLOY", "--version", "1", "--visibility", "selected",
    "--repositories", "app,api", "--branch", "main", "--workflow", ".github/workflows/release.yml",
  ])
  let (_, sec_sub) = secret_policy.subcommand.unwrap()
  let (sec_action, sec_m) = sec_sub.subcommand.unwrap()
  assert_eq(sec_action, "secret-set")
  assert_eq(option(sec_m, "visibility"), Some("selected"))
  assert_eq(option(sec_m, "repositories"), Some("app,api"))
  assert_eq(option(sec_m, "branch"), Some("main"))
  assert_eq(option(sec_m, "workflow"), Some(".github/workflows/release.yml"))
  let team_create = command().parse(argv=[
    "org", "team-create", "acme", "compiler", "--display-name", "Compiler", "--description",
    "Core compiler team",
  ])
  let (_, tc_sub) = team_create.subcommand.unwrap()
  let (tc_action, tc_m) = tc_sub.subcommand.unwrap()
  assert_eq(tc_action, "team-create")
  assert_eq(option(tc_m, "org"), Some("acme"))
  assert_eq(option(tc_m, "team"), Some("compiler"))
  assert_eq(option(tc_m, "display-name"), Some("Compiler"))
  let team_repo = command().parse(argv=[
    "org", "team-repo-set", "acme", "compiler", "demo", "--role", "maintain",
  ])
  let (_, tr_sub) = team_repo.subcommand.unwrap()
  let (tr_action, tr_m) = tr_sub.subcommand.unwrap()
  assert_eq(tr_action, "team-repo-set")
  assert_eq(option(tr_m, "repo"), Some("demo"))
  assert_eq(option(tr_m, "role"), Some("maintain"))
  let mr_team_review = command().parse(argv=[
    "mr", "request-review", "12", "--team", "@acme/compiler",
  ])
  let (mr_g, mr_sub) = mr_team_review.subcommand.unwrap()
  assert_eq(mr_g, "mr")
  let (mr_action, mr_m) = mr_sub.subcommand.unwrap()
  assert_eq(mr_action, "request-review")
  assert_eq(option(mr_m, "team"), Some("@acme/compiler"))
  assert_eq(option(mr_m, "reviewer"), None)
}
