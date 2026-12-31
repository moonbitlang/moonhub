///|
// Discover actions from the public command listing so new commands are covered
// without keeping a second registry. The examples use only double-quoted titles.
test "every action has one parseable example and equivalent help forms" {
  let cli = command()
  let pending : Array[Array[String]] = [[]]
  let mut count = 0
  while pending.pop() is Some(path) {
    guard cli.parse_outcome(argv=[..path, "--help"]) is Help(help) else {
      fail("missing help for \{path.join(" ")}")
    }
    guard cli.parse_outcome(argv=["help", ..path]) is Help(other) else {
      fail("missing help subcommand for \{path.join(" ")}")
    }
    assert_eq(help, other)
    if help.split_once("\nCommands:\n") is Some((_, commands)) {
      for line in commands.split("\n") {
        if line.is_empty() {
          break
        }
        if line.strip_prefix("  ") is Some(entry) &&
          entry.split_once(" ") is Some((name, _)) &&
          name != "help" {
          pending.push([..path, name.to_owned()])
        }
      }
      continue
    }
    let examples = help
      .split("\n")
      .filter_map(line => line.strip_prefix("Example: moonhub "))
      .collect()
    guard examples is [example] else { fail(help) }
    assert_true(example.has_prefix(path.join(" ")), msg=help)
    let argv = []
    for i, part in example.split("\"").collect() {
      if i % 2 == 1 {
        argv.push(part.to_owned())
      } else {
        for word in part.split(" ") {
          if !word.is_empty() {
            argv.push(word.to_owned())
          }
        }
      }
    }
    assert_true(cli.parse_outcome(argv~) is Parsed(_), msg=help)
    count += 1
  }
  assert_eq(count, 101)
}

///|
test "root version requests stop parsing and merge takes an observed SHA" {
  for argv in [["--version"], ["-V"], ["--version", "3", "mr", "merge", "12"]] {
    guard command().parse_outcome(argv~) is Version(text) else {
      fail("missing version")
    }
    assert_eq(text, "moonhub \{MODULE_VERSION}")
  }
  let root = command().parse(argv=[
    "mr",
    "merge",
    "12",
    "--target",
    "main",
    "--merge-base-sha",
    "b".repeat(40),
    "--check-generation",
    "2",
    "--edit-version",
    "3",
    "--match-head-commit",
    "a".repeat(40),
  ])
  assert_eq(option(root, "version"), None)
  assert_eq(
    option(
      root.subcommand.unwrap().1.subcommand.unwrap().1,
      "match-head-commit",
    ),
    Some("a".repeat(40)),
  )
}

///|
test "global flags and configuration propagate across command levels" {
  for
    argv in [
      [
        "--json", "--server", "http://localhost", "mr", "--allow-http", "list", "--token-file",
        "token",
      ],
      [
        "mr", "--json", "list", "--server", "http://localhost", "--allow-http", "--token-file",
        "token",
      ],
      [
        "--allow-http", "--token-file", "token", "mr", "--server", "http://localhost",
        "list", "--json",
      ],
    ] {
    let root = command().parse(argv~, env={
      "MOONHUB_SERVER": "https://example.org",
    })
    let action = root.subcommand.unwrap().1.subcommand.unwrap().1
    for m in [root, action] {
      assert_eq(option(m, "server"), Some("http://localhost"))
      assert_eq(option(m, "token-file"), Some("token"))
      assert_eq(m.flags.get("json"), Some(true))
      assert_eq(m.flags.get("allow-http"), Some(true))
    }
    assert_eq(option(action, "status"), Some("open"))
    assert_eq(option(action, "page"), Some("1"))
  }
}

///|
test "syntax is rejected before authentication or HTTP" {
  for
    argv in [
      ["--status", "open", "mr", "list"],
      ["mr", "--title", "Fix bug", "create"],
      ["mr", "list", "--draft"],
      ["mr", "list", "--version", "3"],
      ["auth", "status", "--page", "2"],
      ["issue", "view"],
      ["mr", "merge", "1", "--version", "2"],
      ["ci", "run", "--branch", "main"],
      ["variable", "delete"],
      [
        "mr", "create", "--title", "Fix", "--body", "body", "--body-file", "a.md",
      ],
      ["mr", "checks", "1", "--timeout", "60"],
      ["mr", "edit", "1", "--edit-version", "2"],
      ["issue", "edit", "1", "--edit-version", "2"],
      ["repo", "edit", "alice/demo"],
      ["mirror", "edit", "1", "--version", "2"],
      ["mirror", "edit", "1", "--branch", "main", "--all-branches"],
      ["api", "POST", "/user", "--input", "body.json", "--field", "a=b"],
    ] {
    assert_true(command().parse_outcome(argv~) is Failed(_), msg=argv.join(" "))
  }
  let api = command().parse(argv=[
    "api", "POST", "/user", "--field", "a=b", "--field", "c=d",
  ])
  assert_eq(api.subcommand.unwrap().1.values.get("field"), Some(["a=b", "c=d"]))
  ignore(
    command().parse(argv=[
      "issue", "edit", "1", "--edit-version", "2", "--title", "Changed", "--assignee",
      "0",
    ]),
  )
}

///|
test "inbox dispatches list by default with local defaults" {
  for argv in [["inbox"], ["inbox", "list"], ["inbox", "--json"]] {
    let root = command().parse(argv~)
    let (name, action) = root.subcommand.unwrap().1.subcommand.unwrap()
    assert_eq(name, "list")
    assert_eq(option(action, "filter"), Some("unread"))
    assert_eq(option(action, "page"), Some("1"))
  }
  let root = command().parse(argv=[
    "inbox", "--filter", "reviews", "--page", "2",
  ])
  let action = root.subcommand.unwrap().1.subcommand.unwrap().1
  assert_eq(option(action, "filter"), Some("reviews"))
  assert_eq(option(action, "page"), Some("2"))
  let discussions = command().parse(argv=["mr", "discussions", "1"])
  assert_eq(
    option(discussions.subcommand.unwrap().1.subcommand.unwrap().1, "filter"),
    Some("all"),
  )
}
