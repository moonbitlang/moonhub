///|
test "repository arguments and environment follow each action's scope" {
  let env = { "MOONHUB_REPOSITORY": "env/demo" }
  let created = command().parse(argv=["repo", "create", "alice/demo"], env~)
  let options = created.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(options, "repository"), Some("alice/demo"))
  assert_eq(option(options, "visibility"), Some("private"))
  for
    argv in [
      ["repo", "create"],
      ["repo", "create", "--repo", "alice/demo"],
      ["repo", "view", "-R", "alice/demo"],
      [
        "repo", "edit", "-R", "alice/demo", "--visibility", "public", "--accept-visibility-change-consequences",
      ],
      ["repo", "list", "--repo", "alice/demo"],
      ["repo", "tree", "alice/demo"],
      ["repo", "log", "alice/demo"],
      ["repo", "branches", "alice/demo"],
      ["repo", "file", "alice/demo", "README.md"],
      ["--repo", "alice/demo", "mr", "list"],
      ["mr", "-R", "alice/demo", "list"],
      ["auth", "status", "-R", "alice/demo"],
      ["inbox", "--repo", "alice/demo"],
      ["ssh-key", "list", "--repo", "alice/demo"],
      ["api", "GET", "/user", "-R", "alice/demo"],
    ] {
    assert_true(
      command().parse_outcome(argv~, env~) is Failed(_),
      msg=argv.join(" "),
    )
  }
  let token = [
    "auth", "token", "create", "--name", "review", "--minutes", "15", "--permission",
    "read", "--output", "review.token",
  ]
  assert_true(command().parse_outcome(argv=token) is Failed(_))
  assert_true(command().parse_outcome(argv=token, env~) is Parsed(_))
}

///|
test "explicit repository overrides the environment and invalid values never fall back" {
  let env = { "MOONHUB_REPOSITORY": "env/demo" }
  for
    (argv, expected) in [
      (["repo", "view"], "env/demo"),
      (["repo", "view", "alice/demo"], "alice/demo"),
      (
        [
          "repo", "edit", "--visibility", "public", "--accept-visibility-change-consequences",
        ],
        "env/demo",
      ),
      (
        [
          "repo", "edit", "alice/demo", "--visibility", "private", "--accept-visibility-change-consequences",
        ],
        "alice/demo",
      ),
      (["repo", "branches", "-R", "alice/demo"], "alice/demo"),
      (["mr", "list", "--repo", "alice/demo"], "alice/demo"),
      (["ci", "list"], "env/demo"),
    ] {
    let root = command().parse(argv~, env~)
    let action = root.subcommand.unwrap().1.subcommand.unwrap().1
    assert_eq(explicit_repo(action).unwrap().path(), expected)
  }
  for
    argv in [
      ["repo", "view", ""],
      ["repo", "create", "invalid"],
      ["issue", "list", "--repo="],
      ["repo", "log", "-R", "invalid"],
    ] {
    let root = command().parse(argv~, env~)
    let action = root.subcommand.unwrap().1.subcommand.unwrap().1
    try explicit_repo(action) catch {
      Invalid(_) => ()
      err => raise err
    } noraise {
      _ => fail("invalid repository accepted")
    }
  }
}

///|
test "repo edit mirrors gh visibility confirmation and value validation" {
  let edit = (args : Array[String]) => {
    let parsed = command().parse(argv=["repo", "edit", "alice/demo", ..args])
    repository_edit_request(parsed.subcommand.unwrap().1.subcommand.unwrap().1)
  }
  assert_eq(
    edit(["--visibility", "public", "--accept-visibility-change-consequences"]),
    { visibility: Public, },
  )
  for
    (args, expected) in [
      (["--visibility", "public"], "--accept-visibility-change-consequences"),
      (
        ["--visibility", "internal", "--accept-visibility-change-consequences"],
        "--visibility must be private or public",
      ),
    ] {
    try ignore(edit(args)) catch {
      Invalid(message) => assert_true(message.contains(expected))
      err => raise err
    } noraise {
      _ => fail("accepted invalid repo edit: " + args.join(" "))
    }
  }
}
