///|
async test "retarget form enforces CSRF preserves errors and shows each revision target" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    ignore(
      @gitops.merge_git(dir, [
        "update-ref",
        "refs/heads/release",
        @gitops.branch_sha(dir, "master"),
      ]),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "master"),
        "source\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Retarget", "", "feature", "master", false,
    )
    let (coords, posted) = review_fixture(pool, scope)
    let path = "/alice/demo/merge-requests/" + mr.number.to_string()
    let (_, html) = @http_test.http_get_path_with_cookie(
      port,
      path + "?edit=header",
      cookie,
    )
    assert_true(html.contains("Target branch"))
    assert_true(html.contains("aria-describedby=\"mr-target-notice\""))
    let token = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let (denied, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "target=release&edit_version=1",
      cookie,
    )
    assert_eq(denied.code, 403)
    let (invalid, error) = @http_test.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "csrf_token=\{token}&target=missing&\{retarget_fields(mr)}",
      cookie,
    )
    assert_eq(invalid.code, 400)
    assert_true(error.contains("role=\"alert\""))
    assert_true(error.contains("value=\"missing\" selected"))
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).target,
      "master",
    )
    let (body_saved, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-body?tab=discussion&\{coords}",
      "csrf_token=\{token}&description=%23+Body+heading&edit_version=1",
      cookie,
    )
    assert_eq(body_saved.code, 303)
    let (stale, stale_html) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-header?tab=discussion&\{coords}",
      "csrf_token=\{token}&title=Retained+title&target=release&\{retarget_fields(mr)}",
      cookie,
    )
    assert_eq(stale.code, 409)
    assert_true(stale_html.contains("Refresh pull request"))
    assert_true(stale_html.contains("value=\"Retained title\""))
    assert_true(stale_html.contains("value=\"release\" selected"))
    let after_body = @collaboration.require_merge_request(
      pool,
      scope,
      mr.number,
    )
    assert_eq(after_body.title, "Retarget")
    assert_eq(after_body.description, "# Body heading")
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-header",
      "csrf_token=\{token}&title=Retained+title&target=release&\{retarget_fields(after_body)}",
      cookie,
    )
    assert_eq(saved.code, 303)
    assert_true(
      @db_test.execution_approval_targets(pool).contains(Some("release")),
    )
    let (_, latest) = @http_test.http_get_path_with_cookie(port, path, cookie)
    assert_true(
      latest.contains(
        "href=\"/alice/demo?rev=refs/heads/release\"><code>release</code></a>",
      ),
    )
    assert_true(latest.contains("Changed target branch from"))
    assert_true(latest.contains("Retained title"))
    assert_true(latest.contains("Body heading"))
    let (_, old) = @http_test.http_get_path_with_cookie(
      port,
      path + "?\{coords}",
      cookie,
    )
    assert_true(
      old.contains(
        "href=\"/alice/demo?rev=refs/heads/master\"><code>master</code></a>",
      ),
    )
    assert_false(old.contains("action=\"\{path}/retarget\""))
    let (cleared, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-body?tab=discussion",
      "csrf_token=\{token}&description=&edit_version=3",
      cookie,
    )
    assert_eq(cleared.code, 303)
    let updated = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(updated.title, "Retained title")
    assert_eq(updated.description, "")
    assert_eq(updated.head_sha, mr.head_sha)
    assert_eq(updated.target, "release")
    let (returned, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "csrf_token=\{token}&target=master&\{retarget_fields(updated)}",
      cookie,
    )
    assert_eq(returned.code, 303)
    let (stale, recovery) = @http_test.http_post_path_with_cookie(
      port,
      path + "/review?tab=changes&\{coords}",
      "csrf_token=\{token}&\{posted}&decision=approved&body=Original",
      cookie,
    )
    assert_eq(stale.code, 409)
    assert_true(recovery.contains("Original</textarea>"))
    assert_true(recovery.contains("data-review-stale"))
  })
}

///|
async test "Conversation preserves intermediate source tips and force pushes without a new comparison" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "first")
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Topic", "", "topic", "master", false,
    )
    let next = @test_support.merge_test_commit(dir, "topic", head, "next")
    for (old, new) in [(head, next), (next, head)] {
      if new == head {
        ignore(
          @gitops.merge_git(dir, ["update-ref", "refs/heads/topic", head, next]),
        )
      }
      let key = @identity.random_hex(16)
      for phase in ["prepared", "committed"] {
        @repository.record_received_transaction(
          pool,
          actor,
          repo,
          key,
          phase,
          "\{old} \{new} refs/heads/topic\n",
          workflow_events=false,
          git_dir=dir,
        )
      }
    }
    let (response, html) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/\{mr.number}?tab=discussion",
      cookie,
    )
    assert_eq(response.code, 200)
    assert_true(html.contains("Pushed to the source branch"))
    assert_true(html.contains("Force-pushed the source branch"))
    for (old, new) in [(head, next), (next, head)] {
      assert_true(
        html.contains(
          "<code title=\"\{old}\">\{short_sha(old)}</code> → <code title=\"\{new}\">\{short_sha(new)}</code>",
        ),
      )
    }
    assert_false(html.contains("Original comparison unavailable"))
  })
}

///|
async test "Web review and merge forms expire after reopen and ready even when all SHAs match" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "change")
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Topic", "", "topic", "master", false,
    )
    let path = "/alice/demo/merge-requests/\{mr.number}"
    let (_, html) = @http_test.http_get_path_with_cookie(port, path, cookie)
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let (missing, draft) = @http_test.http_post_path_with_cookie(
      port,
      path + "/review?tab=changes",
      "csrf_token=\{csrf}&decision=comment&body=Incomplete",
      cookie,
    )
    assert_eq(missing.code, 400)
    assert_true(draft.contains("Incomplete</textarea>"))
    assert_true(draft.contains("data-review-stale"))
    for actions in [["close", "reopen"], ["draft", "ready"]] {
      let (coords, posted) = review_fixture(pool, scope)
      let before = @collaboration.require_merge_request(pool, scope, mr.number)
      for action in actions {
        let current = @collaboration.require_merge_request(
          pool,
          scope,
          mr.number,
        )
        let range = if action == "ready" || action == "reopen" {
          "&" + review_fixture(pool, scope).1
        } else {
          ""
        }
        assert_eq(
          @http_test.http_post_path_with_cookie(
            port,
            path + "/" + action,
            "csrf_token=\{csrf}&edit_version=\{current.edit_version}\{range}",
            cookie,
          ).0.code,
          303,
        )
      }
      let current = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(current.head_sha, Some(head))
      assert_true(current.check_generation > before.check_generation)
      let (rejected, recovery) = @http_test.http_post_path_with_cookie(
        port,
        path + "/review?tab=changes&\{coords}",
        "csrf_token=\{csrf}&\{posted}&decision=comment&body=Old+draft",
        cookie,
      )
      assert_eq(rejected.code, 409)
      assert_true(recovery.contains("Old draft</textarea>"))
      assert_true(recovery.contains("data-review-stale"))
      assert_true(
        recovery.contains(
          "name=\"check_generation\" value=\"\{before.check_generation}\"",
        ),
      )
      for action in ["merge", "jump-queue"] {
        assert_eq(
          @http_test.http_post_path_with_cookie(
            port,
            path + "/" + action,
            "csrf_token=\{csrf}&\{posted}&edit_version=\{before.edit_version}",
            cookie,
          ).0.code,
          409,
        )
      }
      assert_eq(
        @collaboration.require_merge_request(pool, scope, mr.number).job_status,
        "",
      )
      assert_eq(
        @collaboration.merge_review_counts(pool, scope, current),
        (0L, 0L),
      )
      assert_true(
        @collaboration.list_merge_discussions(pool, scope, actor, current, 1L).is_empty(),
      )
      assert_eq(@gitops.branch_sha(dir, "master"), base)
    }
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        path + "/comment",
        "csrf_token=\{csrf}&body=General",
        cookie,
      ).0.code,
      303,
    )
  })
}

///|
fn retarget_fields(mr : @collaboration.MergeRequest) -> String raise {
  let r = @collaboration.current_comparison(mr)
  "original_target=\{@web_context.url_escape_path(r.target_branch)}&target_sha=\{r.target_sha}&head_sha=\{r.source_sha}&base_sha=\{r.base_sha}&check_generation=\{mr.check_generation}&edit_version=\{mr.edit_version}"
}

///|
async test "stale retarget forms cannot authorize unseen commits or publish edits" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    ignore(@db_test.add_bob_to_alice(pool))
    let author = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, author, {
      owner: "alice",
      name: "demo",
    })
    let dir = scope.repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", base]))
    let head = @test_support.merge_test_commit(dir, "feature", base, "first")
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, author, "Original", "", "feature", "master", false,
    )
    let path = "/alice/demo/merge-requests/\{mr.number}"
    let (_, html) = @http_test.http_get_path_with_cookie(
      port,
      path + "?edit=header",
      alice,
    )
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let fields = retarget_fields(mr)
    let reviewer = @identity.active_user_by_name(pool, "alice")
    async fn approve(current : @collaboration.MergeRequest) -> Unit {
      @collaboration.submit_merge_review(
        pool,
        scope,
        dir,
        reviewer,
        mr.number,
        {
          head_sha: current.head_sha.unwrap(),
          merge_base_sha: current.merge_base_sha.unwrap(),
          target: current.target,
          check_generation: current.check_generation,
        },
        Approve("Reviewed"),
      )
    }
    async fn reject(posted : String, action : String, race : Bool) -> Unit {
      let before = @collaboration.require_merge_request(pool, scope, mr.number)
      let refs = @gitops.merge_git(dir, ["show-ref"])
      let events = @db_test.merge_lifecycle_event_count(pool)
      let approvals = @db_test.execution_approval_targets(pool)
      assert_eq(@collaboration.merge_review_counts(pool, scope, before).0, 1L)
      async fn submit() -> (Int32, String) {
        let (response, recovery) = @http_test.http_post_path_with_cookie(
          port,
          path + "/" + action,
          "csrf_token=\{csrf}&title=Retained&target=release&\{posted}",
          alice,
        )
        (response.code, recovery)
      }
      let (status, recovery) = if race {
        let mut result = None
        @async.with_task_group(group => {
          let request = pool.with_transaction(tx => {
            // The first read sees the old generation. Commit only once the
            // retarget transaction is waiting for this row.
            @db_test.advance_check_generation(tx, mr.id)
            let request = group.spawn(submit)
            @async.with_timeout(5000, () => {
              while @db_test.blocked_writers(tx) == 0L {
                @async.pause()
              }
            })
            request
          })
          result = Some(request.wait())
        })
        result.unwrap()
      } else {
        submit()
      }
      assert_eq(status, 409)
      assert_true(recovery.contains("Refresh pull request"))
      assert_true(recovery.contains("value=\"Retained\""))
      assert_true(recovery.contains("value=\"release\" selected"))
      let after = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(after.target, before.target)
      assert_eq(after.title, before.title)
      assert_eq(after.edit_version, before.edit_version)
      assert_eq(
        after.check_generation,
        before.check_generation + (if race { 1L } else { 0L }),
      )
      assert_eq(after.range_activity_id, before.range_activity_id)
      assert_eq(@collaboration.merge_review_counts(pool, scope, after).0, 1L)
      assert_eq(@gitops.merge_git(dir, ["show-ref"]), refs)
      assert_eq(@db_test.execution_approval_targets(pool), approvals)
      assert_false(@db_test.review_event_count(pool))
      assert_eq(@db_test.merge_lifecycle_event_count(pool), events)
    }
    approve(mr)
    let next = @test_support.merge_test_commit(dir, "feature", head, "unseen")
    reject(fields, "edit-header", false)
    let pending = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(@collaboration.merge_comparison_status(pending), "pending")
    let pushed = @collaboration.refresh_merge_request(pool, scope, dir, pending)
    approve(pushed)
    reject(
      fields,
      "edit-header?tab=discussion&base_sha=\{base}&head_sha=\{head}&target=master",
      false,
    )
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/feature", head, next]),
    )
    let reverted = @collaboration.refresh_merge_request(
      pool, scope, dir, pushed,
    )
    assert_true(reverted.check_generation > mr.check_generation)
    approve(reverted)
    reject(fields, "retarget", false)
    let fresh = retarget_fields(reverted)
    reject("edit_version=1", "edit-header", false)
    for
      key in [
        "head_sha", "base_sha", "target_sha", "original_target", "check_generation",
        "edit_version",
      ] {
      reject(
        fresh.replace_all(old=key + "=", new="omitted="),
        "retarget",
        false,
      )
    }
    reject(fresh, "edit-header?version=1", false)
    reject(fresh + "&version=1", "retarget", false)
    reject(
      fresh.replace_all(
        old="original_target=master",
        new="original_target=other",
      ),
      "edit-header",
      false,
    )
    reject(fresh, "edit-header", true)
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    let original = retarget_fields(current)
    ignore(
      @test_support.merge_test_commit(dir, "master", base, "new target tip"),
    )
    reject(original, "edit-header", false)
    let pending = @collaboration.require_merge_request(pool, scope, mr.number)
    let moved = @collaboration.refresh_merge_request(pool, scope, dir, pending)
    assert_eq(@collaboration.merge_comparison_status(moved), "current")
    assert_eq(moved.merge_base_sha, current.merge_base_sha)
    assert_eq(moved.check_generation, current.check_generation)
    reject(original, "edit-header", false)
    reject(
      retarget_fields(moved).replace_all(
        old="edit_version=1",
        new="edit_version=2",
      ),
      "edit-header",
      false,
    )
    // A title-only edit needs no comparison and grants no execution permission.
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/edit-header",
      "csrf_token=\{csrf}&title=Renamed&target=master&edit_version=1",
      alice,
    )
    assert_eq(saved.code, 303)
    let renamed = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(renamed.title, "Renamed")
    assert_eq(@db_test.execution_approval_count(pool), 0)
    let (_, header) = @http_test.http_get_path_with_cookie(
      port,
      path + "?edit=header",
      bob,
    )
    let token = @http_test.extract_attr(
      header, "name=\"csrf_token\"", "value=\"",
    )
    let (edited, _) = @http_test.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "csrf_token=\{token}&target=release&\{retarget_fields(renamed)}",
      bob,
    )
    assert_eq(edited.code, 303)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).target,
      "release",
    )
    assert_eq(@db_test.execution_approval_count(pool), 0)
    assert_eq(@db_test.merge_lifecycle_event_count(pool), 2L)
  })
}
