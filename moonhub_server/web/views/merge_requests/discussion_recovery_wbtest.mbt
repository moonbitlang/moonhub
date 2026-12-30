///|
async test "failed discussion actions show the current thread and retain the reply" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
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
    let (_, page) = @http_test.http_get_path_with_cookie(port, detail, alice)
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    let (created, _) = @http_test.http_post_path_with_cookie(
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
      @http_test.http_post_path_with_cookie(port, resolve, state, alice).0.code,
      303,
    )
    let (conflict, current) = @http_test.http_post_path_with_cookie(
      port, resolve, state, alice,
    )
    assert_eq(conflict.code, 400)
    assert_true(
      current.contains("discussion state changed; reload before saving"),
    )
    assert_true(current.contains(">Reopen discussion</button>"))
    assert_true(current.contains("name=\"state_version\" value=\"2\""))
    assert_false(current.contains("class=\"error-page\""))
    let reply = "csrf_token=\{csrf}&discussion=\{id}&version=1&body=Keep+my+reply+%5Bfile%5D%28%2Falice%2Fdemo%2Fattachments%2Fmissing%29"
    let (invalid, retained) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/reply",
      reply,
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
    let (conversation_error, conversation) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/reply?tab=discussion&version=1",
      reply,
      alice,
    )
    let thread_url = "\{detail}?tab=discussion&version=1&discussion=\{id}"
    assert_eq(conversation_error.code, 400)
    assert_eq(
      conversation_error.headers.get("x-moonhub-recovery-location"),
      Some(thread_url + "#discussion-\{id}"),
    )
    assert_true(conversation.contains("discussion-reply\" open=\"\""))
    assert_true(
      conversation.contains(
        ">Keep my reply [file](/alice/demo/attachments/missing)</textarea>",
      ),
    )
    let (reload, thread) = @http_test.http_get_path_with_cookie(
      port, thread_url, alice,
    )
    assert_eq(reload.code, 200)
    assert_true(thread.contains("aria-label=\"Conversation timeline\""))
    assert_true(thread.contains("id=\"discussion-\{id}\""))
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
