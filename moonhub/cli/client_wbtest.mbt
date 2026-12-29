///|
test "CLI server validation rejects credential leaking destinations and malformed numbers" {
  assert_eq(
    validate_server("https://moonhub.example/", false),
    "https://moonhub.example",
  )
  assert_eq(
    validate_server("http://127.0.0.1:8080", true),
    "http://127.0.0.1:8080",
  )
  for
    server in [
      "http://example.com", "https://user@example.com", "https://example.com/path",
      "https://example.com?query", "https://example.com#frag", "https://example.com\n",
    ] {
    try validate_server(server, false) catch {
      Invalid(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid server")
    }
  }
  assert_eq(escape("a b/中"), "a%20b%2F%E4%B8%AD")
  for id in ["0", "01", "-1", "9223372036854775808", "1x"] {
    try decimal(id) catch {
      Invalid(_) => ()
      err => raise err
    } noraise {
      _ => fail("invalid id")
    }
  }
}

///|
test "attachment upload accepts file and repository options" {
  let parsed = command().parse(argv=[
    "attachment", "upload", "--file", "/tmp/report.pdf", "--repo", "compiler/moonhub",
    "--json",
  ])
  let action = parsed.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(action, "file"), Some("/tmp/report.pdf"))
  assert_eq(option(action, "repo"), Some("compiler/moonhub"))
  let (group, options) = parsed.subcommand.unwrap()
  assert_eq(group, "attachment")
  assert_eq(options.subcommand.unwrap().0, "upload")
}

///|
test "nested collaboration commands retain global options" {
  let parsed = command().parse(argv=[
    "mr",
    "review",
    "3",
    "--server",
    "https://moonhub.example",
    "--repo",
    "compiler/moonhub",
    "--target",
    "main",
    "--merge-base-sha",
    "b".repeat(40),
    "--check-generation",
    "2",
    "--commit",
    "a".repeat(40),
    "--decision",
    "approved",
    "--json",
  ])
  assert_eq(option(parsed, "repo"), None)
  assert_eq(option(parsed, "commit"), None)
  assert_true(parsed.flags.get("json") == Some(true))
  let (group, options) = parsed.subcommand.unwrap()
  assert_eq(group, "mr")
  let (action, options) = options.subcommand.unwrap()
  assert_eq(action, "review")
  assert_eq(option(options, "repo"), Some("compiler/moonhub"))
  assert_eq(option(options, "commit"), Some("a".repeat(40)))
  assert_eq(option(options, "number"), Some("3"))
}

///|
test "MR comment lifecycle commands retain explicit revisions" {
  for action in ["delete-comment", "restore-comment"] {
    let parsed = command().parse(argv=[
      "mr", action, "10", "--version", "1", "--comment", "9223372036854775807", "--json",
    ])
    let options = parsed.subcommand.unwrap().1.subcommand.unwrap().1
    assert_eq(option(options, "version"), Some("1"))
    assert_eq(option(options, "comment"), Some("9223372036854775807"))
    assert_eq(option(options, "number"), Some("10"))
  }
}

///|
test "MR edit accepts a target branch with its observed edit version" {
  let parsed = command().parse(argv=[
    "mr", "edit", "4", "--target", "release/stable", "--edit-version", "2",
  ])
  let parsed = parsed.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(parsed, "target"), Some("release/stable"))
  assert_eq(option(parsed, "edit-version"), Some("2"))
}

///|
test "discussion commands retain independent discussion and state IDs" {
  for
    action in [
      "discussions", "reply", "resolve-discussion", "reopen-discussion",
    ] {
    let extra = match action {
      "discussions" => ["--page", "3"]
      "reply" => ["--body-file", "reply.md"]
      _ => ["--state-version", "2"]
    }
    let parsed = command().parse(
      argv=["mr", action, "10", "--discussion", "9223372036854775807", ..extra],
    )
    let options = parsed.subcommand.unwrap().1.subcommand.unwrap().1
    assert_eq(option(options, "discussion"), Some("9223372036854775807"))
    assert_eq(option(options, extra[0][2:].to_owned()), Some(extra[1]))
  }
}

///|
test "repository inference matches only the configured server and terminal output strips controls" {
  let server = "https://moonhub.example"
  assert_eq(
    remote_repo("ssh://git@moonhub.example:12222/compiler/moonhub.git", server).map(repo => {
        repo.path()
      },
    ),
    Some("compiler/moonhub"),
  )
  assert_eq(
    remote_repo("git@moonhub.example:compiler/moonhub.git", server).map(repo => {
      repo.path()
    }),
    Some("compiler/moonhub"),
  )
  assert_true(
    remote_repo("git@github.com:compiler/moonhub.git", server) is None,
  )
  assert_eq(
    remote_repo("https://moonhub.example/compiler/moonhub.git", server).map(repo => {
      repo.path()
    }),
    Some("compiler/moonhub"),
  )
  assert_eq(
    remote_repo("ssh://git@moonhub.example:12222/compiler/docs.git.git", server).map(repo => {
        repo.path()
      },
    ),
    Some("compiler/docs.git"),
  )
  assert_eq(parse_cli_repo("compiler/docs.git").path(), "compiler/docs.git")
  assert_eq(terminal_text("before\u{001b}[31m\nafter"), "before [31m after")
}

///|
test "repository inference compares complete IPv6 hosts across Git transports" {
  let server = "https://[2001:db8::1]:8443"
  for
    remote in [
      "ssh://git@[2001:db8::1]:12222/team/repo.git", "https://[2001:db8::1]/team/repo.git",
      "git@[2001:0DB8:0:0:0:0:0:1]:team/repo.git",
    ] {
    assert_eq(
      remote_repo(remote, server).map(repo => repo.path()),
      Some("team/repo"),
      msg=remote,
    )
  }
  for
    remote in [
      "ssh://git@[2001:db8::2]:12222/team/other.git", "git@[2001:db8::2]:team/other.git",
      "ssh://git@[2001:db8::1/team/other.git", "ssh://git@[2001:db8::1]other/team/other.git",
      "./some/path@host:team/other.git",
    ] {
    assert_true(remote_repo(remote, server) is None, msg=remote)
  }
  assert_true(
    remote_repo("./some/path@host:team/other.git", "https://host") is None,
  )
}

///|
test "MR diff accepts a commit without a revision number" {
  let sha = "1234567890abcdef1234567890abcdef12345678"
  let parsed = command().parse(argv=[
    "mr", "diff", "12", "--commit", sha, "--json",
  ])
  let parsed = parsed.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(parsed, "version"), None)
  assert_eq(option(parsed, "commit"), Some(sha))
}

///|
test "CLI help discovers closing directives and the merge preview" {
  for
    args in [
      ["--help"],
      ["mr", "--help"],
      ["mr", "create", "--help"],
      ["mr", "edit", "--help"],
      ["mr", "merge", "--help"],
    ] {
    guard command().parse_outcome(argv=args) is Help(help) else {
      fail("missing command help")
    }
    assert_true(help.contains("Closes"), msg=help)
    assert_true(help.contains("merge"), msg=help)
  }
  guard command().parse_outcome(argv=["mr", "view", "--help"]) is Help(help) else {
    fail("missing view help")
  }
  assert_true(help.contains("closing_issue_numbers"))
}

///|
test "CLI merge accepts the observed metadata version to confirm closures" {
  let parsed = command().parse(argv=[
    "mr",
    "merge",
    "1",
    "--target",
    "main",
    "--merge-base-sha",
    "b".repeat(40),
    "--check-generation",
    "2",
    "--match-head-commit",
    "a".repeat(40),
    "--edit-version",
    "3",
  ])
  let parsed = parsed.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(parsed, "match-head-commit"), Some("a".repeat(40)))
  assert_eq(option(parsed, "edit-version"), Some("3"))
}

///|
test "failed-only rerun flag is available on CI rerun" {
  let parsed = command().parse(argv=["ci", "rerun", "9", "--failed"])
  assert_eq(
    parsed.subcommand.unwrap().1.subcommand.unwrap().1.flags.get("failed"),
    Some(true),
  )
  assert_true(
    command().parse_outcome(argv=["ci", "cancel", "9", "--failed"]) is Failed(_),
  )
}

///|
test "repo listing, MR defaults, checkout and release commands are discoverable" {
  let listing = command().parse(argv=[
    "repo", "list", "--namespace", "moonbit", "--page", "2", "--json",
  ])
  assert_eq(
    option(listing.subcommand.unwrap().1.subcommand.unwrap().1, "namespace"),
    Some("moonbit"),
  )

  assert_true(
    command().parse_outcome(argv=["--namespace", "moonbit", "repo", "list"])
    is Failed(_),
  )

  let create = command().parse(argv=[
    "mr", "create", "--title", "Feature", "--body", "Details", "--push",
  ])
  let create_options = create.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(create_options, "title"), Some("Feature"))
  assert_eq(option(create_options, "body"), Some("Details"))
  assert_eq(create_options.flags.get("push"), Some(true))
  assert_eq(option(create_options, "source"), None)

  let checkout = command().parse(argv=[
    "mr", "checkout", "12", "--branch", "review-12",
  ])
  assert_eq(
    option(checkout.subcommand.unwrap().1.subcommand.unwrap().1, "branch"),
    Some("review-12"),
  )

  let publish = command().parse(argv=[
    "release", "publish", "42", "--repo", "moonbit/moonhub",
  ])
  assert_eq(publish.subcommand.unwrap().1.subcommand.unwrap().0, "publish")
}

///|
test "structured diff and inline comments accept the same bounded context option" {
  for
    args in [
      ["mr", "diff", "1", "--format", "structured", "--context-lines", "23"],
      [
        "mr",
        "inline-comment",
        "1",
        "--base-sha",
        "a".repeat(40),
        "--head-sha",
        "b".repeat(40),
        "--target",
        "main",
        "--path",
        "a.txt",
        "--side",
        "new",
        "--start-line",
        "1",
        "--body-file",
        "comment.md",
        "--context-lines",
        "23",
      ],
    ] {
    let parsed = command().parse(argv=args)
    let (_, group) = parsed.subcommand.unwrap()
    let (_, action) = group.subcommand.unwrap()
    assert_eq(option(action, "context-lines"), Some("23"))
  }
}

///|
test "MR review and queue actions require every observed field locally" {
  for action in ["review", "merge", "jump-queue"] {
    let flags = [
      ("--target", "main"),
      ("--merge-base-sha", "b".repeat(40)),
      ("--check-generation", "2"),
    ]
    if action == "review" {
      flags.push(("--commit", "a".repeat(40)))
      flags.push(("--decision", "approved"))
    } else {
      flags.push(("--match-head-commit", "a".repeat(40)))
      flags.push(("--edit-version", "3"))
    }
    for (missing, _) in flags {
      let argv = ["mr", action, "12"]
      for (key, value) in flags {
        if key != missing {
          argv.push(key)
          argv.push(value)
        }
      }
      assert_true(
        command().parse_outcome(argv~) is Failed(_),
        msg=action + " " + missing,
      )
    }
  }
}
