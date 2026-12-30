///|
async test "retarget form enforces CSRF preserves errors and shows each revision target" {
  @web_testkit.with_repository_test_app((port, pool, root, cookie, _) => {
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
    let (_, html) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?edit=header",
      cookie,
    )
    assert_true(html.contains("Target branch"))
    assert_true(html.contains("aria-describedby=\"mr-target-notice\""))
    let token = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let (denied, _) = @web_testkit.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "target=release&edit_version=1",
      cookie,
    )
    assert_eq(denied.code, 403)
    let (invalid, error) = @web_testkit.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "csrf_token=\{token}&target=missing&edit_version=1",
      cookie,
    )
    assert_eq(invalid.code, 400)
    assert_true(error.contains("role=\"alert\""))
    assert_true(error.contains("value=\"missing\" selected"))
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).target,
      "master",
    )
    let (body_saved, _) = @web_testkit.http_post_path_with_cookie(
      port,
      path + "/edit-body?tab=discussion&\{coords}",
      "csrf_token=\{token}&description=%23+Body+heading&edit_version=1",
      cookie,
    )
    assert_eq(body_saved.code, 303)
    let (stale, stale_html) = @web_testkit.http_post_path_with_cookie(
      port,
      path + "/edit-header?tab=discussion&\{coords}",
      "csrf_token=\{token}&title=Retained+title&target=release&edit_version=1",
      cookie,
    )
    assert_eq(stale.code, 400)
    assert_true(stale_html.contains("merge request changed"))
    assert_true(stale_html.contains("value=\"Retained title\""))
    assert_true(stale_html.contains("value=\"release\" selected"))
    let after_body = @collaboration.require_merge_request(
      pool,
      scope,
      mr.number,
    )
    assert_eq(after_body.title, "Retarget")
    assert_eq(after_body.description, "# Body heading")
    let (saved, _) = @web_testkit.http_post_path_with_cookie(
      port,
      path + "/edit-header",
      "csrf_token=\{token}&title=Retained+title&target=release&edit_version=2",
      cookie,
    )
    assert_eq(saved.code, 303)
    let (_, latest) = @web_testkit.http_get_path_with_cookie(port, path, cookie)
    assert_true(
      latest.contains(
        "href=\"/alice/demo?rev=refs/heads/release\"><code>release</code></a>",
      ),
    )
    assert_true(latest.contains("Changed target branch from"))
    assert_true(latest.contains("Retained title"))
    assert_true(latest.contains("Body heading"))
    let (_, old) = @web_testkit.http_get_path_with_cookie(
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
    let (cleared, _) = @web_testkit.http_post_path_with_cookie(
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
    let (returned, _) = @web_testkit.http_post_path_with_cookie(
      port,
      path + "/retarget",
      "csrf_token=\{token}&target=master&edit_version=\{updated.edit_version}",
      cookie,
    )
    assert_eq(returned.code, 303)
    let (stale, recovery) = @web_testkit.http_post_path_with_cookie(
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
  @web_testkit.with_repository_test_app((port, pool, root, cookie, _) => {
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
    let (response, html) = @web_testkit.http_get_path_with_cookie(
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
  @web_testkit.with_repository_test_app((port, pool, root, cookie, _) => {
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
    let (_, html) = @web_testkit.http_get_path_with_cookie(port, path, cookie)
    let csrf = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let (missing, draft) = @web_testkit.http_post_path_with_cookie(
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
          @web_testkit.http_post_path_with_cookie(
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
      let (rejected, recovery) = @web_testkit.http_post_path_with_cookie(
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
          @web_testkit.http_post_path_with_cookie(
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
      @web_testkit.http_post_path_with_cookie(
        port,
        path + "/comment",
        "csrf_token=\{csrf}&body=General",
        cookie,
      ).0.code,
      303,
    )
  })
}
