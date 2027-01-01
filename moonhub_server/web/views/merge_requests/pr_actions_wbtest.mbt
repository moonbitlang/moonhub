///|
async test "PR shows total lines added and removed, allows editing inline comments, and offers source branch deletion after merge" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    ignore(@db_test.add_bob_to_alice(pool))
    let owner = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, owner, {
      owner: "alice",
      name: "demo",
    })
    let dir = scope.repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    // README.md starts with 1 line; replacing it with 3 lines yields +3 / -1.
    let head = @test_support.merge_test_commit(
      dir,
      "feature/totals",
      base,
      "alpha\nbeta\ngamma\n",
      preserve_files=true,
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, owner, "PR Totals And Actions", "", "feature/totals", "master",
      false,
    )
    let detail = "/alice/demo/merge-requests/\{mr.number}"
    // #379: Total lines added and removed appear on both Overview and Files changed tabs.
    let (overview_status, overview) = @http_test.http_get_path_with_cookie(
      port, detail, alice,
    )
    assert_eq(overview_status.code, 200)
    assert_true(
      overview.contains(
        "class=\"workspace-stats pr-diff-totals\" aria-label=\"3 lines added, 1 lines removed\"><span class=\"additions\">+3</span> <span class=\"deletions\">−1</span></span>",
      ),
    )
    let (changes_status, changes) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=changes",
      alice,
    )
    assert_eq(changes_status.code, 200)
    assert_true(
      changes.contains(
        "class=\"workspace-stats pr-diff-totals\" aria-label=\"3 lines added, 1 lines removed\"><span class=\"additions\">+3</span> <span class=\"deletions\">−1</span></span>",
      ),
    )
    // #386: Author can open inline edit form, save edited comment, and stale versions preserve draft.
    let csrf = @http_test.extract_attr(
      overview, "name=\"csrf_token\"", "value=\"",
    )
    let (_, posted) = review_fixture(pool, scope)
    let placeholders = "document_id=&file_id=&hunk_id=&diff_page=&mode=&ignore_comments=&ignore_tests=&context_lines=\{@diff_protocol.context_lines}"
    let (created, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/inline-comment",
      "csrf_token=\{csrf}&\{posted}&path=README.md&side=new&start_line=1&end_line=1&body=Original+inline&\{placeholders}",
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
    let (_, bob_view) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=discussion&discussion=\{id}",
      bob,
    )
    assert_false(bob_view.contains("Edit comment"))
    let (edit_status, edit_form) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=discussion&discussion=\{id}&edit_comment=\{id}",
      alice,
    )
    assert_eq(edit_status.code, 200)
    assert_true(edit_form.contains("/edit-comment"))
    assert_true(edit_form.contains(">Original inline</textarea>"))
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/edit-comment?tab=discussion",
      "csrf_token=\{csrf}&comment=\{id}&discussion=\{id}&version=1&body=Edited+inline",
      alice,
    )
    assert_eq(saved.code, 303)
    let (_, after_edit) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=discussion&discussion=\{id}",
      alice,
    )
    assert_true(after_edit.contains("Edited inline"))
    assert_false(after_edit.contains("Original inline"))
    // Stale version returns 409 and preserves draft text in the edit form.
    let (stale, stale_html) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/edit-comment?tab=discussion",
      "csrf_token=\{csrf}&comment=\{id}&discussion=\{id}&version=99&body=Conflicting+draft",
      alice,
    )
    assert_eq(stale.code, 409)
    assert_true(
      stale_html.contains("comment version changed; reload before saving"),
    )
    assert_true(stale_html.contains(">Conflicting draft</textarea>"))
    // #392: Merge PR, verify "Delete source branch" button appears, submit POST, verify gone.
    let updated = @collaboration.require_merge_request(pool, scope, mr.number)
    let (queued, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/merge",
      "csrf_token=\{csrf}&\{posted}&edit_version=\{updated.edit_version}",
      alice,
    )
    assert_eq(queued.code, 303)
    assert_true(@collaboration.run_next_merge_job(pool, root))
    let (merged_status, merged_html) = @http_test.http_get_path_with_cookie(
      port, detail, alice,
    )
    assert_eq(merged_status.code, 200)
    assert_true(merged_html.contains("/delete-source-branch"))
    assert_true(merged_html.contains("Delete source branch"))
    // Non-author non-manager Bob does not see the delete button.
    let (_, bob_merged) = @http_test.http_get_path_with_cookie(
      port, detail, bob,
    )
    assert_false(bob_merged.contains("/delete-source-branch"))
    let (deleted, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/delete-source-branch",
      "csrf_token=\{csrf}&head_sha=\{head}",
      alice,
    )
    assert_eq(deleted.code, 303)
    assert_eq(
      @gitops.branch_shas(dir, ["feature/totals"]).get("feature/totals"),
      None,
    )
    let (after_delete_status, after_delete) = @http_test.http_get_path_with_cookie(
      port, detail, alice,
    )
    assert_eq(after_delete_status.code, 200)
    assert_false(after_delete.contains("/delete-source-branch"))
    assert_true(after_delete.contains("Deleted the source branch"))
  })
}
