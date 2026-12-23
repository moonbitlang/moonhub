///|
test "native entry point discovers server and management commands" {
  let parser = moonhub_command()
  guard parser.parse_outcome(argv=["--help"]) is Help(help) else {
    fail("native root help is unavailable")
  }
  for
    name in [
      "serve", "migrate", "provider", "runner", "repo-create", "pipeline-rerun",
    ] {
    assert_true(help.contains(name), msg=name)
  }
  assert_false(help.contains("ssh-authorized-key"))
  assert_false(help.contains("job-git-hook"))
  for
    command in [
      "migrate", "repo-create", "deploy-key-add", "storage-check", "oidc-check",
      "provider", "runner",
    ] {
    guard parser.parse_outcome(argv=[command, "--help"]) is Help(direct) &&
      parser.parse_outcome(argv=["help", command]) is Help(nested) else {
      fail("missing command help: " + command)
    }
    assert_eq(direct, nested)
  }
}

///|
test "native invocation preserves server and SSH deployment arguments" {
  let parser = moonhub_command()
  for
    argv in [
      ["/data/repos", "--assets", "/app/assets", "--port", "8080"],
      ["serve", "/data/repos", "--assets", "/app/assets", "--port", "8080"],
    ] {
    let (name, options) = parser.parse(argv~).subcommand.unwrap()
    assert_eq(name, "serve")
    assert_eq(single_value(options, "root"), Some("/data/repos"))
    assert_eq(single_value(options, "assets"), Some("/app/assets"))
  }
  let (_, options) = parser.parse(argv=[
    "pipeline-rerun", "owner/repo", "27", "--db", "/data/db",
  ]).subcommand.unwrap()
  assert_eq(single_value(options, "repository"), Some("owner/repo"))
  assert_eq(single_value(options, "number"), Some("27"))
  assert_eq(single_value(options, "db"), Some("/data/db"))
  let (name, _) = parser.parse(argv=[
    "git-http-hook", "/data/context", "prepared",
  ]).subcommand.unwrap()
  assert_eq(name, "git-http-hook")
}
