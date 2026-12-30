///|
async test "discussion previews bound escaped multibyte list responses and retain complete details" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "previews", base, "preview\n"))
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Preview budget", "", "previews", "master", false,
    )
    let body = "中\n\"\\".repeat(4999)
    let mut first_id = 0L
    for _ in 0..<50 {
      @collaboration.submit_merge_review(pool, alice, mr, 1L, Comment(body))
      let id = @collaboration.list_merge_discussions(pool, scope, alice, mr, 1L)[0].id
      first_id = id
      for _ in 0..<3 {
        ignore(
          @collaboration.reply_merge_discussion(
            pool, scope, alice, mr, id, body,
          ),
        )
      }
    }
    let path = "/repos/alice/demo/mrs/1/discussions"
    let (status, result) = @http_test.api_request(
      port,
      path,
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(@utf8.encode(result.stringify()).length() < 4194304)
    guard result is { "items": Array(items), "has_more": False, .. } else {
      fail("discussion list missing")
    }
    assert_eq(items.length(), 50)
    assert_true(
      items[0]
      is {
        "root": { "body": String(preview), "body_truncated": True, .. },
        "replies": Array(replies),
        ..
      } &&
      preview.length() == 512 &&
      replies.length() == 3,
    )
    let (_, detail) = @http_test.api_request(
      port,
      path + "?discussion=" + first_id.to_string(),
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      detail
      is {
        "discussion": {
          "root": { "body": String(full), "body_truncated": False, .. },
          ..
        },
        ..
      } &&
      full == body,
    )
  })
}
