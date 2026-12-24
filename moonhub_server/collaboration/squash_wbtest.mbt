///|
async test "squash excludes original predecessors and quotes untrusted description trailers" {
  @test_support.with_git_test_repo((_, dir) => {
    let base = @gitops.branch_sha(dir, "master")
    let tree = @gitops.merge_git(dir, ["rev-parse", base + "^{tree}"])
      .trim()
      .to_owned()
    let first = account_git_identity(@ids.Id::new(1L), "alice")
    let second = account_git_identity(@ids.Id::new(2L), "bob")
    let primary = account_git_identity(@ids.Id::new(3L), "admin")
    let a = @gitops.create_commit(
      dir,
      tree~,
      parents=[base],
      author=first,
      committer=first,
      message="first",
      failure_message="fixture",
    )
    let b = @gitops.create_commit(
      dir,
      tree~,
      parents=[a],
      author=second,
      committer=first,
      message="feature\n\nCo-authored-by: Example <8+example@users.noreply.moonhub.invalid>\n\nBody\n\nCo-authored-by: Other <2+bob@users.noreply.moonhub.invalid>\nco-authored-by: Carol <4+carol@users.noreply.moonhub.invalid>\nCo-authored-by: Private <private@example.com>\n Fake <5+fake@users.noreply.moonhub.invalid>\nCo-authored-by: Admin <3+admin@users.noreply.moonhub.invalid>\n",
      failure_message="fixture",
    )
    let source = @gitops.create_commit(
      dir,
      tree~,
      parents=[b],
      author={ name: "Private", email: "private@example.com", },
      committer=first,
      message="code\n\n```\n\nCo-authored-by: Example <8+example@users.noreply.moonhub.invalid>\n",
      failure_message="fixture",
    )
    let desc = "description\n---\n\ncO-AUTHORED-BY: Fake <fake@example.com>"
    let expected = "Co-authored-by: bob <2+bob@users.noreply.moonhub.invalid>\nCo-authored-by: Carol <4+carol@users.noreply.moonhub.invalid>\n"
    // The same A may have been squashed, merged as a second parent, or
    // replayed with a new committer.
    let replay = @gitops.create_commit(
      dir,
      tree~,
      parents=[base],
      author=first,
      committer=primary,
      message="first",
      failure_message="fixture",
    )
    let squash = @gitops.create_commit(
      dir,
      tree~,
      parents=[base],
      author=primary,
      committer=primary,
      message="prior",
      failure_message="fixture",
    )
    let merge = @gitops.create_commit(
      dir,
      tree~,
      parents=[base, a],
      author=primary,
      committer=primary,
      message="prior",
      failure_message="fixture",
    )
    for parent in [squash, merge, replay] {
      let msg = squash_message(
        dir,
        "subject",
        desc,
        primary.email,
        source,
        parent,
        Some([a]),
      )
      assert_eq(
        @gitops.merge_git(dir, ["interpret-trailers", "--parse"], input=msg),
        expected,
      )
      assert_true(msg.contains("> cO-AUTHORED-BY: Fake"))
      assert_false(msg.contains("private@example.com"))
    }
    let oversized = @gitops.create_commit(
      dir,
      tree~,
      parents=[base],
      author=second,
      committer=primary,
      message="x".repeat(524288),
      failure_message="fixture",
    )
    assert_true(squash_authors(dir, primary.email, oversized, base, []) is None)
    let fallback = squash_message(
      dir,
      "subject",
      desc,
      primary.email,
      source,
      base,
      None,
    )
    assert_eq(
      @gitops.merge_git(dir, ["interpret-trailers", "--parse"], input=fallback),
      "",
    )
    assert_eq(
      squash_authors(dir, primary.email, source, base, []).unwrap().length(),
      3,
    )
    assert_true(
      squash_authors(dir, primary.email, source, base, Array::make(101, a))
      is None,
    )
  })
}

///|
test "squash bounds output by count and UTF-8 bytes without cutting a trailer" {
  for name in ["Bob", "中".repeat(120)] {
    let authors : SquashAuthors = { seen: Set([]), lines: [], bytes: 0, }
    for i in 1..<51 {
      authors.add(name, "\{i}+bob@users.noreply.moonhub.invalid")
    }
    assert_true(authors.bytes <= 4096)
    assert_eq(authors.bytes, @utf8.encode(authors.lines.join("")).length())
    assert_true(authors.lines.iter().all(line => line.has_suffix(">\n")))
    if name == "Bob" {
      assert_eq(authors.lines.length(), 32)
    } else {
      assert_true(authors.lines.length() < 32 && authors.bytes > 3600)
    }
  }
}
