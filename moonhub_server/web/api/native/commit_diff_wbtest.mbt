///|
async test "MR diff API exposes full and per-commit comparison identities with repository scope" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let git_dir = "\{root}/alice/demo.git"
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "diff", "read", 1)
    let outside = @identity.create_access_token(pool, bob, "diff", "read", 1)
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let base = @gitops.branch_sha(git_dir, "master")
    let first = @test_support.merge_test_commit(
      git_dir, "feature", base, "one\n",
    )
    let second = @test_support.merge_test_commit(
      git_dir, "feature", first, "two\n",
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, git_dir, alice, "Diff API", "", "feature", "master", false,
    )
    let url = "/repos/alice/demo/mrs/1/diff?page=1"
    let (status, all) = @web_testkit.api_request(
      port,
      url,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      all
      is {
        "comparison": String("all"),
        "commit_sha": Null,
        "base_sha": String(value),
        ..
      } &&
      value == base,
    )
    let (status, selected) = @web_testkit.api_request(
      port,
      url + "&commit=" + second,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      selected
      is {
        "comparison": String("commit"),
        "commit_sha": String(selected_sha),
        "base_sha": String(value),
        "head_sha": String(head),
        "parent_count": Number(1, ..),
        ..
      } &&
      value == first &&
      head == second &&
      selected_sha == second,
    )
    assert_true(
      selected is { "patch": String(patch), .. } && patch.contains("-one\n+two"),
    )
    let tag = @gitops.merge_git(
        git_dir,
        ["mktag"],
        input="object \{second}\ntype commit\ntag review-tag\ntagger Fixture <fixture@example.invalid> 1704153600 +0000\n\nTag note\n",
      )
      .trim()
      .to_owned()
    for commit in [base, tag, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] {
      let (status, _) = @web_testkit.api_request(
        port,
        url + "&commit=" + commit,
        read,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 404)
    }
    let (status, _) = @web_testkit.api_request(
      port,
      url + "&commit=HEAD",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 400)
    let (status, _) = @web_testkit.api_request(
      port,
      url + "&commit=" + second,
      outside,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 404)
    let unrelated = @test_support.merge_test_commit(
      git_dir, "other", base, "not reviewed\n",
    )
    for
      (start, end, expected) in [
        (base, first, 200),
        (first, second, 200),
        (unrelated, second, 404),
        (base, unrelated, 404),
        (base, tag, 404),
        (tag, second, 404),
      ] {
      let (status, comparison) = @web_testkit.api_request(
        port,
        url +
        "&base_sha=\{start}&head_sha=\{end}&target=master&target_sha=\{base}",
        read,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, expected)
      if expected == 200 {
        assert_true(
          comparison is { "base_sha": String(a), "head_sha": String(b), .. } &&
          a == start &&
          b == end,
        )
      }
    }
    let url = url + "&base_sha=\{base}&head_sha=\{second}&target=master"
    let third = @test_support.merge_test_commit(
      git_dir, "feature", second, "three\n",
    )
    ignore(@collaboration.refresh_merge_request(pool, scope, git_dir, mr))
    let (status, _) = @web_testkit.api_request(
      port,
      url + "&commit=" + third,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 404)
    let (status, selected) = @web_testkit.api_request(
      port,
      url + "&commit=" + first,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(selected is { "head_sha": String(value), .. } && value == first)
  })
}
