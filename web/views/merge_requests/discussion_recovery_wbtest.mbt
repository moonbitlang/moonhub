///|
async test "failed discussion actions show the current thread and retain the reply" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, _) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(
      @test_support.merge_test_commit(dir, "feature", base, "New content\n"),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Discussion", "", "feature", "master", false,
    )
    let detail = "/alice/demo/merge-requests/\{mr.number}"
    let (_, page) = @web_testkit.http_get_path_with_cookie(port, detail, alice)
    let csrf = @web_testkit.extract_attr(
      page, "name=\"csrf_token\"", "value=\"",
    )
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/inline-comment",
      "csrf_token=\{csrf}&version=1&path=README.md&side=new&start_line=1&end_line=1&body=Root+comment",
      alice,
    )
    assert_eq(created.code, 303)
    let location = created.headers.get("location").unwrap()
    let id = location
      .split("discussion=")
      .last()
      .unwrap()
      .split("&")
      .next()
      .unwrap()
    let state = "csrf_token=\{csrf}&discussion=\{id}&state_version=1"
    let resolve = detail + "/resolve-discussion"
    assert_eq(
      @web_testkit.http_post_path_with_cookie(port, resolve, state, alice).0.code,
      303,
    )
    let (conflict, current) = @web_testkit.http_post_path_with_cookie(
      port, resolve, state, alice,
    )
    assert_eq(conflict.code, 400)
    assert_true(
      current.contains("discussion state changed; reload before saving"),
    )
    assert_true(current.contains(">Reopen discussion</button>"))
    assert_true(current.contains("name=\"state_version\" value=\"2\""))
    assert_false(current.contains("class=\"error-page\""))
    let (invalid, retained) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/reply",
      "csrf_token=\{csrf}&discussion=\{id}&version=1&body=Keep+my+reply+%5Bfile%5D%28%2Falice%2Fdemo%2Fattachments%2Fmissing%29",
      alice,
    )
    assert_eq(invalid.code, 400)
    assert_eq(
      invalid.headers.get("x-moonhub-recovery-location"),
      Some("\{detail}?discussion=\{id}#discussion-\{id}"),
    )
    assert_true(retained.contains("invalid attachment URL"))
    assert_true(retained.contains("discussion-reply\" open=\"\""))
    assert_true(
      retained.contains(
        ">Keep my reply [file](/alice/demo/attachments/missing)</textarea>",
      ),
    )
    assert_false(retained.contains("class=\"error-page\""))
    assert_eq(
      @collaboration.merge_discussion(
        pool,
        scope,
        actor,
        mr,
        @web_context.positive_resource_number(id.to_owned()),
      ).reply_count,
      0L,
    )
  })
}
