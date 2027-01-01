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
    let (coords, posted) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/\{mr.number}"
    let (_, page) = @http_test.http_get_path_with_cookie(port, detail, alice)
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    let location_fields = "csrf_token=\{csrf}&\{posted}&path=README.md&side=new&start_line=1&end_line=1&body=Root+comment"
    let placeholders = "file_id=&hunk_id=&diff_page=&mode=&ignore_comments=&ignore_tests=&context_lines=\{@diff_protocol.context_lines}"
    for
      partial in [
        "document_id=invalid&\{placeholders}",
        "document_id=&file_id=&hunk_id=&diff_page=2&mode=&ignore_comments=&ignore_tests=",
        "context_lines=23",
      ] {
      let (rejected, recovery) = @http_test.http_post_path_with_cookie(
        port,
        detail + "/inline-comment",
        "\{location_fields}&\{partial}",
        alice,
      )
      assert_eq(rejected.code, 400)
      assert_true(recovery.contains("Root comment</textarea>"))
    }
    let (created, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/inline-comment",
      "\{location_fields}&document_id=&\{placeholders}",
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
    let reply = "csrf_token=\{csrf}&discussion=\{id}&body=Keep+my+reply+%5Bfile%5D%28%2Falice%2Fdemo%2Fattachments%2Fmissing%29"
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
      detail + "/reply?tab=discussion&\{coords}",
      reply,
      alice,
    )
    let thread_url = "\{detail}?tab=discussion&\{coords}&discussion=\{id}"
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

///|
async test "revoked write access rejects review submission with 403 and preserves unsent text" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let owner = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, owner, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "revoked-review",
        @gitops.branch_sha(dir, "master"),
        "protected change\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, owner, "Secret PR Title", "", "revoked-review", "master",
      false,
    )
    ignore(@db_test.make_repository_public(pool))
    ignore(@db_test.add_bob_to_alice(pool))
    let (coords, posted) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/\{mr.number}"
    let (_, bob_page) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=changes",
      bob,
    )
    let bob_csrf = @http_test.extract_attr(
      bob_page, "name=\"csrf_token\"", "value=\"",
    )
    // Revoke Bob's write access while the repo remains public (read access retained).
    ignore(@db_test.remove_bob_membership(pool))
    let (public_rejected, public_body) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/review?tab=changes&" + coords,
      "csrf_token=\{bob_csrf}&\{posted}&decision=changes_requested&body=Keep+my+unsent+review+text",
      bob,
    )
    assert_eq(public_rejected.code, 403)
    assert_true(
      public_body.contains(
        "Your repository write access changed, so this review could not be submitted.",
      ),
    )
    assert_true(public_body.contains("aria-label=\"Unsent review\""))
    assert_true(public_body.contains("<pre>Keep my unsent review text</pre>"))
    assert_false(public_body.contains(">Submit review</button>"))
    assert_false(public_body.contains("class=\"error-page\""))
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr), (0L, 0L))

    // Also revoke read access (make repository private): return 403 with user's text only,
    // without disclosing repository or PR metadata.
    ignore(@db_test.make_repository_private(pool))
    let (private_rejected, private_body) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/review?tab=changes&" + coords,
      "csrf_token=\{bob_csrf}&\{posted}&decision=changes_requested&body=Private+unsent+draft",
      bob,
    )
    assert_eq(private_rejected.code, 403)
    assert_true(private_body.contains("aria-label=\"Unsent review\""))
    assert_true(private_body.contains("<pre>Private unsent draft</pre>"))
    assert_false(private_body.contains("Secret PR Title"))
    assert_false(private_body.contains("revoked-review"))
    assert_false(private_body.contains(">Submit review</button>"))

    // Missing PR numbers still return 404 for contributors who retain write access.
    let (_, alice_page) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=changes",
      alice,
    )
    let alice_csrf = @http_test.extract_attr(
      alice_page, "name=\"csrf_token\"", "value=\"",
    )
    let (missing_res, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/999/review?tab=changes",
      "csrf_token=\{alice_csrf}&\{posted}&decision=comment&body=Hello",
      alice,
    )
    assert_eq(missing_res.code, 404)
  })
}
