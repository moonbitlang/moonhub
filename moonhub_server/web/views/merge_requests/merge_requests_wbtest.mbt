///|
async test "migrated links redirect to their historical target and allow a subrange of the latest comparison" {
  @web_testkit.with_repository_test_app(legacy=true, (
    port,
    pool,
    root,
    alice,
    _,
  ) => {
    let dir = "\{root}/alice/demo.git"
    let base = @gitops.branch_sha(dir, "master")
    let first = @test_support.merge_test_commit(dir, "topic", base, "first\n")
    let latest = @test_support.merge_test_commit(
      dir, "topic", first, "latest\n",
    )
    @db_test.seed_legacy_pr_link(pool, base, first, latest)
    @database.initialize_db(
      pool,
      pr_ref_evidence=@db_test.fixture_pr_evidence(pool),
    )
    let path = "/alice/demo/merge-requests/42?tab=commits"
    let (redirect, _) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "&version=1",
      alice,
    )
    let fixed = path +
      "&base_sha=\{base}&head_sha=\{first}&target=old-target&target_sha=\{base}"
    assert_eq(redirect.code, 303)
    assert_eq(redirect.headers.get("location"), Some(fixed))
    let (response, page) = @web_testkit.http_get_path_with_cookie(
      port, fixed, alice,
    )
    assert_eq(response.code, 200)
    assert_true(page.contains("old-target"))
    let selected = path +
      "&base_sha=\{first}&head_sha=\{latest}&target=master&target_sha=\{base}"
    let (response, page) = @web_testkit.http_get_path_with_cookie(
      port, selected, alice,
    )
    assert_eq(response.code, 200)
    assert_true(page.contains("base_sha=\{first}&amp;head_sha=\{latest}"))
  })
}

///|
async test "merge request HTTP routes enforce CSRF roles and current revision" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, bob) => {
    let git_dir = "\{root}/alice/demo.git"
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "feature",
        @gitops.branch_sha(git_dir, "master"),
        "source\n",
      ),
    )
    let (forbidden, _) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests", bob,
    )
    assert_eq(forbidden.code, 404)
    let (page, html) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/new", alice,
    )
    assert_eq(page.code, 200)
    let token = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let form = "title=Review&source=feature&target=master"
    let (invalid, _) = @web_testkit.http_post_path_with_cookie(
      port, "/alice/demo/merge-requests", form, alice,
    )
    assert_eq(invalid.code, 403)
    let (created, body) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests",
      "csrf_token=\{token}&\{form}",
      alice,
    )
    assert_eq(created.code, 303, msg=body)
    let (detail, html) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice,
    )
    assert_eq(detail.code, 200)
    assert_true(detail.headers.get("cache-control") is Some("no-store"))
    assert_true(html.contains("Review"))
    let token = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let scope = @repository.repository_scope(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      { owner: "alice", name: "demo", },
    )
    let (obsolete, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/merge",
      "csrf_token=\{token}&version=obsolete",
      alice,
    )
    assert_eq(obsolete.code, 400)
    let (coords, posted) = review_fixture(pool, scope)
    let path = "/alice/demo/merge-requests/1"
    assert_false(html.contains("id=\"mr-version\""))
    assert_false(html.contains("name=\"version\""))
    let (checks, page) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?tab=checks&\{coords}",
      alice,
    )
    assert_eq(checks.code, 200)
    assert_true(page.contains("id=\"pr-checks\""))
    let mr = @collaboration.require_merge_request(pool, scope, 1L)
    let (history, _) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?tab=commits&activity=\{mr.range_activity_id}",
      alice,
    )
    assert_eq(history.code, 303)
    assert_eq(
      history.headers.get("location"),
      Some(path + "?tab=commits&\{coords}"),
    )
    let (unmapped, _) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?version=1",
      alice,
    )
    assert_eq(unmapped.code, 404)
    let (conflicting, _) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?version=1&\{coords}",
      alice,
    )
    assert_eq(conflicting.code, 400)
    let (stale, _) = @web_testkit.http_post_path_with_cookie(
      port,
      path + "/merge",
      "csrf_token=\{token}&\{posted.replace_all(old=mr.head_sha.unwrap(),new="0".repeat(40))}&edit_version=1",
      alice,
    )
    assert_eq(stale.code, 409)
    let (self_review, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/review",
      "csrf_token=\{token}&\{posted}&decision=approved",
      alice,
    )
    assert_eq(self_review.code, 403)
    let (commented, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/comment",
      "csrf_token=\{token}&body=%3Cscript%3Ebad%3C%2Fscript%3E",
      alice,
    )
    assert_eq(commented.code, 303)
    let (_, discussion) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice,
    )
    assert_true(discussion.contains("&lt;script&gt;bad&lt;/script&gt;"))
    assert_true(!discussion.contains("<script>bad</script>"))
    let (changes, diff) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1?tab=changes", alice,
    )
    assert_eq(changes.code, 200)
    assert_true(diff.contains("data-inline-review=\"\"><pre data-patch=\"\">"))
    let (queued, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/merge",
      "csrf_token=\{token}&\{posted}&edit_version=1",
      alice,
    )
    assert_eq(queued.code, 303)
    assert_true(@collaboration.run_next_merge_job(pool, root))
    let (_, merged) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice,
    )
    assert_true(merged.contains("Merged as"))
    let actor = @identity.active_user_by_name(pool, "alice")
    let credit = "data-merged-by=\"\{actor.id.to_string()}\">Merged by \{actor.display_name} (@alice)"
    assert_true(merged.contains(credit))
    let other = @identity.active_user_by_name(pool, "bob")
    @identity.update_profile(pool, actor, other.display_name, None)
    let renamed = "data-merged-by=\"\{actor.id.to_string()}\">Merged by \{other.display_name} (@alice)"
    let sha = @gitops.branch_sha(git_dir, "master")
    for
      route in [
        "merge-requests/1",
        "merge-requests?status=merged",
        "commits",
        "commit/\{sha}",
      ] {
      let (response, page) = @web_testkit.http_get_path_with_cookie(
        port,
        "/alice/demo/" + route,
        alice,
      )
      assert_eq(response.code, 200)
      assert_eq(page.split(renamed).count(), 2, msg=route)
      assert_false(page.contains("@users.noreply.moonhub.invalid"))
    }
    let source = @gitops.branch_sha(git_dir, "feature")
    let (_, page) = @web_testkit.http_get_path_with_cookie(
      port,
      "/alice/demo/commit/" + source,
      alice,
    )
    assert_true(page.contains("/merge-requests/1"))
    assert_false(page.contains("data-merged-by="))
  })
}

///|
async test "pull request status tabs count all matching rows independently of pagination" {
  @web_testkit.with_repository_test_app((port, pool, _, alice, bob) => {
    @db_test.seed_repository_issues(pool)
    ignore(@db_test.add_bob_to_alice(pool))
    @db_test.seed_merge_list_review_requests(pool)
    let list = "/alice/demo/merge-requests"
    for
      (suffix, cookie, counts) in [
        ("?q=fixture+pr", alice, [53, 1, 1]),
        ("?q=fixture+pr&page=2", alice, [53, 1, 1]),
        ("?q=fixture+pr&page=3", alice, [53, 1, 1]),
        ("?status=merged&q=missing", alice, [0, 0, 0]),
        ("?status=merged&q=fixture+pr&mine=author", alice, [53, 1, 1]),
        ("?status=merged&q=fixture+pr&mine=author", bob, [0, 0, 0]),
        ("?status=closed&q=fixture+pr&mine=reviews", bob, [1, 0, 1]),
        ("?status=closed&q=pr+54&mine=reviews", bob, [0, 0, 1]),
        ("?mine=reviews", bob, [1, 0, 1]),
      ] {
      let (response, html) = @web_testkit.http_get_path_with_cookie(
        port,
        list + suffix,
        cookie,
      )
      assert_eq(response.code, 200, msg=suffix)
      for i, status in ["open", "merged", "closed"] {
        assert_true(
          html.contains(
            ">\{status} <span class=\"pr-tab-count\">\{counts[i]}</span></a>",
          ),
          msg="\{suffix} \{status}",
        )
      }
    }
    let (_, html) = @web_testkit.http_get_path_with_cookie(
      port,
      list + "?q=fixture+pr&mine=author&page=2",
      alice,
    )
    assert_true(html.contains("Fixture PR 1</a>"))
    assert_false(html.contains("Fixture PR 4</a>"))
    assert_true(
      html.contains(
        "?status=merged&amp;q=fixture%20pr&amp;mine=author\">merged <span",
      ),
    )
  })
}

///|
async test "pull request list searches titles, exact numbers, and both branch names" {
  @web_testkit.with_repository_test_app((port, pool, _, alice, _) => {
    @db_test.seed_repository_issues(pool)
    @db_test.seed_merge_list_updates(pool)
    let list = "/alice/demo/merge-requests"
    for
      (suffix, title, status, count) in [
        ("?q=FiXtUrE+PR+53", "Fixture PR 53", "open", 1),
        ("?q=4", "Review by number", "open", 14),
        ("?q=%214", "Review by number", "open", 1),
        ("?q=%234", "Review by number", "open", 1),
        ("?q=FIX%2Bui", "Fixture PR 1", "open", 1),
        ("?status=closed&q=LEASE%2Fnext", "Fixture PR 54", "closed", 1),
      ] {
      let (response, html) = @web_testkit.http_get_path_with_cookie(
        port,
        list + suffix,
        alice,
      )
      assert_eq(response.code, 200, msg=suffix)
      assert_true(html.contains("\{title}</a>"), msg=suffix)
      assert_false(html.contains("Other repository PR"), msg=suffix)
      assert_true(
        html.contains(
          ">\{status} <span class=\"pr-tab-count\">\{count}</span></a>",
        ),
        msg=suffix,
      )
    }
  })
}

///|
async test "pull request list sorts by updates and preserves filters across pages" {
  @web_testkit.with_repository_test_app((port, pool, _, alice, _) => {
    @db_test.seed_repository_issues(pool)
    @db_test.seed_merge_list_updates(pool)
    let list = "/alice/demo/merge-requests"
    let filters = "?status=open&q=feature&mine=author"
    let (default_response, newest) = @web_testkit.http_get_path_with_cookie(
      port,
      list + filters,
      alice,
    )
    assert_eq(default_response.code, 200)
    assert_true(newest.contains("Fixture PR 53</a>"))
    assert_false(newest.contains("Fixture PR 1</a>"))
    let order = filters + "&sort=updated"
    let (response, recent) = @web_testkit.http_get_path_with_cookie(
      port,
      list + order,
      alice,
    )
    assert_eq(response.code, 200)
    let commented = recent.find("Fixture PR 1</a>").unwrap()
    let edited = recent.find("Fixture PR 2</a>").unwrap()
    let newest_number = recent.find("Fixture PR 53</a>").unwrap()
    assert_true(commented < edited && edited < newest_number)
    assert_false(recent.contains("Fixture PR 5</a>"))
    assert_true(recent.contains("<option value=\"updated\" selected"))
    assert_true(recent.contains("datetime=\"2025-01-03T12:00:00Z\""))
    let forward = "\{order}&page=2"
    assert_true(
      recent.contains(forward.replace_all(old="&", new="&amp;") + "\">Next</a>"),
    )
    assert_true(
      recent.contains(
        order
        .replace_all(old="status=open", new="status=merged")
        .replace_all(old="&", new="&amp;") +
        "\">merged <span",
      ),
    )
    let (next, older) = @web_testkit.http_get_path_with_cookie(
      port,
      list + forward,
      alice,
    )
    assert_eq(next.code, 200)
    let fifth = older.find("Fixture PR 5</a>").unwrap()
    let fourth = older.find("Review by number</a>").unwrap()
    let third = older.find("Fixture PR 3</a>").unwrap()
    assert_true(fifth < fourth && fourth < third)
    assert_false(older.contains("Fixture PR 1</a>"))
    assert_true(
      older.contains(
        order.replace_all(old="&", new="&amp;") + "&amp;page=1\">Previous</a>",
      ),
    )
  })
}

///|
async test "pull request branch summaries distinguish open closed and merged requests" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, bob) => {
    ignore(@db_test.add_bob_to_alice(pool))
    let author = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, author, {
      owner: "alice",
      name: "demo",
    })
    let dir = scope.repo.git_dir(root)
    let master = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", master]))
    ignore(@test_support.merge_test_commit(dir, "feature", master, "source\n"))
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, author, "Review", "", "feature", "master", false,
    )
    let (original, _) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/\{mr.number}"
    let (open, html) = @web_testkit.http_get_path_with_cookie(port, detail, bob)
    assert_eq(open.code, 200)
    assert_true(
      html.contains("class=\"mr-branch-summary\">Bob wants to merge "),
    )
    assert_true(
      html.contains(
        "href=\"/alice/demo?rev=refs/heads/feature\"><code>feature</code></a>",
      ),
    )
    assert_true(
      html.contains(
        "href=\"/alice/demo?rev=refs/heads/master\"><code>master</code></a>",
      ),
    )
    let csrf = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let (closed, _) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/close",
      "csrf_token=\{csrf}&edit_version=\{mr.edit_version}",
      bob,
    )
    assert_eq(closed.code, 303)
    let (response, html) = @web_testkit.http_get_path_with_cookie(
      port, detail, bob,
    )
    assert_eq(response.code, 200)
    assert_true(
      html.contains("class=\"mr-branch-summary\">Bob proposed merging "),
    )
    assert_true(html.contains(" · Closed without merging</p>"))
    let closed = @collaboration.require_merge_request(pool, scope, mr.number)
    let (reopened, _) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/reopen",
      "csrf_token=\{csrf}&edit_version=\{closed.edit_version}",
      bob,
    )
    assert_eq(reopened.code, 303)
    let (response, html) = @web_testkit.http_get_path_with_cookie(
      port, detail, alice,
    )
    assert_eq(response.code, 200)
    let csrf = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let reopened = @collaboration.require_merge_request(pool, scope, mr.number)
    let (retargeted, _) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/retarget",
      "csrf_token=\{csrf}&target=release&edit_version=\{reopened.edit_version}",
      alice,
    )
    assert_eq(retargeted.code, 303)
    let updated = @collaboration.require_merge_request(pool, scope, mr.number)
    let (_, posted) = review_fixture(pool, scope)
    let (queued, _) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/merge",
      "csrf_token=\{csrf}&\{posted}&edit_version=\{updated.edit_version}",
      alice,
    )
    assert_eq(queued.code, 303)
    assert_true(@collaboration.run_next_merge_job(pool, root))
    let (response, html) = @web_testkit.http_get_path_with_cookie(
      port, detail, alice,
    )
    assert_eq(response.code, 200)
    assert_true(html.contains("class=\"mr-branch-summary\">Merged "))
    assert_true(
      html.contains(
        "href=\"/alice/demo?rev=refs/heads/release\"><code>release</code></a>",
      ),
    )
    assert_true(
      html.contains(
        " · Opened by Bob · <span data-merged-by=\"1\">Merged by Alice (@alice)</span></p>",
      ),
    )
    ignore(@gitops.merge_git(dir, ["tag", "feature", master]))
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/feature"]))
    let (response, html) = @web_testkit.http_get_path_with_cookie(
      port,
      detail + "?\{original}",
      alice,
    )
    assert_eq(response.code, 200)
    assert_true(
      html.contains("class=\"mr-branch-summary\">Bob proposed merging "),
    )
    assert_true(
      html.contains("class=\"mr-branch-reference\"><code>feature</code>"),
    )
    assert_true(html.contains("data-copy-branch=\"feature\""))
    assert_true(
      html.contains(
        "href=\"/alice/demo?rev=refs/heads/master\"><code>master</code></a>",
      ),
    )
    assert_true(html.contains(" · Merged into "))
    assert_true(
      html.contains(
        "href=\"/alice/demo?rev=refs/heads/release\"><code>release</code></a>",
      ),
    )
  })
}

///|
async test "MR descriptions discussion roots and replies link local references" {
  @web_testkit.with_repository_test_app((port, pool, root, cookie, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let git_dir = scope.repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "feature",
        @gitops.branch_sha(git_dir, "master"),
        "references\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, git_dir, actor, "References", "See #34 and !12", "feature", "master",
      false,
    )
    @collaboration.submit_merge_comment(pool, actor, mr, "Related #56 and !78")
    let root = @collaboration.list_merge_discussions(pool, scope, actor, mr, 1L)[0]
    ignore(
      @collaboration.reply_merge_discussion(
        pool,
        scope,
        actor,
        mr,
        root.id,
        "Reply #90 and !21",
      ),
    )
    let (response, html) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", cookie,
    )
    assert_eq(response.code, 200)
    for
      path in [
        "issues/34", "merge-requests/12", "issues/56", "merge-requests/78", "issues/90",
        "merge-requests/21",
      ] {
      assert_true(html.contains("href=\"/alice/demo/\{path}\""), msg=path)
    }
  })
}

///|
async test "conversation cursor pages chronological roots and preserves old reply permalinks" {
  @web_testkit.with_repository_test_app((port, pool, root, cookie, _) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let source = @test_support.merge_test_commit(
      dir,
      "feature",
      @gitops.branch_sha(dir, "master"),
      "Updated file\n",
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Timeline", "", "feature", "master", false,
    )
    @collaboration.submit_merge_comment(pool, alice, mr, "First comment")
    let first = @collaboration.list_merge_activity(pool, mr, 1L)[0].id
    let reply = @collaboration.reply_merge_discussion(
      pool, scope, alice, mr, first, "First reply",
    )
    for i in 1..<52 {
      ignore(
        @db_test.seed_merge_comment(
          pool,
          mr.id,
          alice.id,
          "Comment number \{i}.",
        ),
      )
    }
    ignore(
      @test_support.merge_test_commit(
        dir, "feature", source, "Another revision\n",
      ),
    )
    reconcile_direct_branch_change(pool, root, mr.id)
    let url = "/alice/demo/merge-requests/1"
    let (_, newest) = @web_testkit.http_get_path_with_cookie(port, url, cookie)
    assert_true(
      newest.contains("Conversation <span class=\"pr-tab-count\">53</span>"),
    )
    assert_true(newest.contains("Updated branches"))
    assert_false(newest.contains("First comment"))
    let cursor = @web_testkit.extract_attr(
      newest, "&amp;before=", "&amp;before=",
    )
    let (_, older) = @web_testkit.http_get_path_with_cookie(
      port,
      url + "?before=" + cursor,
      cookie,
    )
    assert_true(older.contains("First comment"))
    assert_true(older.contains("First reply"))
    assert_false(older.contains("Comment number 51."))
    let (_, linked) = @web_testkit.http_get_path_with_cookie(
      port,
      url + "?discussion=\{first}&comment=\{reply}",
      cookie,
    )
    assert_true(linked.contains("id=\"comment-\{reply}\""))
    assert_true(linked.contains("No description provided."))
  })
}

///|
// Raw fixture writes bypass receive hooks. Make the MR due for reconciliation.
async fn reconcile_direct_branch_change(
  pool : @database.Database,
  root : String,
  mr_id : Int64,
) -> Unit {
  ignore(@db_test.poll_comparison(pool, mr_id))
  assert_true(
    @collaboration.refresh_next_merge_request(
      pool,
      root,
      request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
    ),
  )
}

///|
async fn review_fixture(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> (String, String) {
  let mr = @collaboration.require_merge_request(pool, scope, 1L)
  let r = @collaboration.current_comparison(mr)
  let coords = "base_sha=\{r.base_sha}&head_sha=\{r.source_sha}&target=\{@web_context.url_escape_path(r.target_branch)}&target_sha=\{r.target_sha}"
  (coords, coords + "&check_generation=\{mr.check_generation}")
}

///|
fn escaped_coords(value : String) -> String {
  value.replace_all(old="&", new="&amp;")
}
