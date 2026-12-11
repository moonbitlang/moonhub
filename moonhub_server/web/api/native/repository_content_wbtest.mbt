///|
async test "repository content API reads pinned commits with read tokens" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let reader = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let outsider = @identity.create_access_token(
      pool, bob, "outsider", "read", 1,
    )
    let dir = root + "/alice/demo.git"
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(
      dir,
      "release/stable",
      base,
      "pinned source\n",
      preserve_files=true,
    )
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Read retained source", "", "release/stable", "master",
      false,
    )
    assert_eq(@collaboration.merge_revision(pool, mr).source_sha, head)
    let later = @test_support.merge_test_commit(
      dir,
      "release/stable",
      base,
      "new source\n",
      preserve_files=true,
    )
    let path = "/repos/alice/demo/"
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "branches",
        "",
        None,
        prefix="/-/api/v1",
      ).0,
      401,
    )
    for endpoint in ["branches", "tree", "file?path=README.md", "commits"] {
      assert_eq(
        @web_testkit.api_request(
          port,
          path + endpoint,
          outsider,
          None,
          prefix="/-/api/v1",
        ).0,
        404,
      )
    }
    let (status, branches) = @web_testkit.api_request(
      port,
      path + "branches",
      reader,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    guard branches is { "items": Array(items), .. } else {
      fail("missing branches")
    }
    assert_true(
      items
      .iter()
      .any(item => {
        item is { "name": String("release/stable"), "sha": String(tip), .. } &&
        tip == later
      }),
    )
    let alternate = @test_support.merge_test_commit(
      dir, "alternate", base, "alternate content\n",
    )
    ignore(@gitops.run_git(dir, ["replace", later, alternate]))
    ignore(@gitops.run_git(dir, ["replace", head, alternate]))
    let original_blob = @gitops.run_git(
        dir,
        ["rev-parse", head + ":README.md"],
        object_mode=RawObjects,
      )
      .trim()
      .to_owned()
    let alternate_blob = @gitops.run_git(dir, [
        "rev-parse",
        alternate + ":README.md",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.run_git(dir, ["replace", original_blob, alternate_blob]))
    let query = "ref=release%2Fstable&path=src"
    let (status, tree) = @web_testkit.api_request(
      port,
      path + "tree?" + query,
      reader,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      tree
      is {
        "sha": String(sha),
        "items": [{ "name": String("main.mbt"), "type": String("blob"), .. }],
        ..
      } &&
      sha == later,
    )
    let (status, pinned_tree) = @web_testkit.api_request(
      port,
      path + "tree?ref=" + head,
      reader,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(pinned_tree is { "sha": String(sha), .. } && sha == head)
    let (status, file) = @web_testkit.api_request(
      port,
      path + "file?path=README.md&ref=" + head,
      reader,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      file
      is {
        "sha": String(sha),
        "encoding": String("utf-8"),
        "content": String("pinned source\n"),
        ..
      } &&
      sha == head,
    )
    let (status, commits) = @web_testkit.api_request(
      port,
      path + "commits?ref=" + head,
      reader,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      commits
      is {
        "items": [
          {
            "sha": String(first),
            "subject": String("Update release/stable: pinned source"),
            ..
          },
          { "sha": String(second), .. },
        ],
        "has_more": False,
        ..
      } &&
      first == head &&
      second == base,
    )

    let hidden = @test_support.merge_test_commit(
      dir, "temporary", base, "hidden\n",
    )
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/moonhub/test-private", hidden]),
    )
    ignore(@gitops.run_git(dir, ["update-ref", "-d", "refs/heads/temporary"]))
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "tree?ref=" + hidden,
        reader,
        None,
        prefix="/-/api/v1",
      ).0,
      404,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "tree?ref=refs%2Fmoonhub%2Ftest-private",
        reader,
        None,
        prefix="/-/api/v1",
      ).0,
      404,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "tree?ref=master%5E",
        reader,
        None,
        prefix="/-/api/v1",
      ).0,
      400,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "tree?path=README.md",
        reader,
        None,
        prefix="/-/api/v1",
      ).0,
      404,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "file?path=..%2FREADME.md",
        reader,
        None,
        prefix="/-/api/v1",
      ).0,
      400,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "file?path=README.md%00suffix",
        reader,
        None,
        prefix="/-/api/v1",
      ).0,
      400,
    )
  })
}

///|
async test "repository content API bounds files and lists empty repositories" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(pool, alice, "writer", "write", 1)
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos",
        token,
        Some({ "owner": "alice", "name": "unborn-content" }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_true(@repository.run_next_repository_job(pool, root, None))
    let uri = "/repos/alice/unborn-content/"
    for endpoint in ["branches", "tree", "commits"] {
      let (status, body) = @web_testkit.api_request(
        port,
        uri + endpoint,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      assert_true(body is { "items": [], "has_more": False, .. })
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        uri + "file?path=README.md",
        token,
        None,
        prefix="/-/api/v1",
      ).0,
      404,
    )

    let dir = root + "/alice/demo.git"
    let base = @gitops.branch_sha(dir, "master")
    let large = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="x".repeat(262145),
      )
      .trim()
      .to_owned()
    let binary = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="a\u{0}b",
      )
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input="100644 blob \{large}\tlarge.txt\n100644 blob \{binary}\tbinary.dat\n",
      )
      .trim()
      .to_owned()
    let sha = @gitops.merge_git(dir, [
        "commit-tree", tree, "-p", base, "-m", "Read limits",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.run_git(dir, ["update-ref", "refs/heads/archive", sha]))
    let path = "/repos/alice/demo/file?ref=archive&path="
    assert_eq(
      @web_testkit.api_request(
        port,
        path + "large.txt",
        token,
        None,
        prefix="/-/api/v1",
      ).0,
      400,
    )
    let (status, body) = @web_testkit.api_request(
      port,
      path + "binary.dat",
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      body
      is {
        "encoding": String("base64"),
        "content": String("YQBi"),
        "size": String("3"),
        ..
      },
    )

    let commands = []
    for index in 0..<51 {
      commands.push("update refs/heads/page-\{index} \{base}\n")
    }
    ignore(
      @gitops.merge_git(dir, ["update-ref", "--stdin"], input=commands.join("")),
    )
    let branches = "/repos/alice/demo/branches?page="
    let (_, first) = @web_testkit.api_request(
      port,
      branches + "1",
      token,
      None,
      prefix="/-/api/v1",
    )
    let (_, second) = @web_testkit.api_request(
      port,
      branches + "2",
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      first is { "items": Array(items), "has_more": True, .. } &&
      items.length() == 50,
    )
    assert_true(second is { "items": [_, _, _], "has_more": False, .. })
  })
}
