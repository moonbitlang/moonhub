///|
async test "issue pages enforce repository permissions CSRF and output escaping" {
  @web_testkit.with_repository_test_app((port, pool, _, alice, bob) => {
    let (denied, _) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues", bob,
    )
    assert_eq(denied.code, 404)
    let (_, form) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/new", alice,
    )
    let token = @web_testkit.extract_attr(
      form, "name=\"csrf_token\"", "value=\"",
    )
    let (forged, _) = @web_testkit.http_post_path_with_cookie(
      port, "/alice/demo/issues", "title=Issue&assignee=1", alice,
    )
    assert_eq(forged.code, 403)
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues",
      "csrf_token=\{token}&title=Issue&description=%3Cscript%3Ebad%3C%2Fscript%3E&assignee=1",
      alice,
    )
    assert_eq(created.code, 303)
    assert_true(created.headers.get("location") is Some("/alice/demo/issues/1"))
    let (detail, body) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/1", alice,
    )
    assert_eq(detail.code, 200)
    assert_true(detail.headers.get("cache-control") is Some("no-store"))
    assert_true(body.contains("&lt;script&gt;bad&lt;/script&gt;"))
    assert_true(!body.contains("<script>bad</script>"))
    let (invalid_comment, discussion) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues/1/comment",
      "csrf_token=\{token}&body=+++",
      alice,
    )
    assert_eq(invalid_comment.code, 400)
    assert_true(discussion.contains("comment must contain 1-20000 characters"))
    assert_true(discussion.contains("maxlength=\"20000\">   </textarea>"))
    assert_false(discussion.contains("class=\"error-page\""))
    let (commented, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues/1/comment",
      "csrf_token=\{token}&body=Details",
      alice,
    )
    assert_eq(commented.code, 303)
    let (closed, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues/1/close",
      "csrf_token=\{token}&edit_version=1",
      alice,
    )
    assert_eq(closed.code, 303)
    let (_, list) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues?status=closed&assigned=me&q=Issue", alice,
    )
    assert_true(list.contains("/alice/demo/issues/1"))
    let (stale, current) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues/1/reopen",
      "csrf_token=\{token}&edit_version=1",
      alice,
    )
    assert_eq(stale.code, 400)
    assert_true(current.contains("this issue changed; reload before saving"))
    assert_true(current.contains("name=\"edit_version\" value=\"2\""))
    let scope = @repository.repository_scope(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      { owner: "alice", name: "demo", },
    )
    assert_eq(
      @collaboration.require_issue(
        pool,
        scope,
        @collaboration.IssueNumber::new(1L),
      ).status,
      "closed",
    )
    let (reopened, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues/1/reopen",
      "csrf_token=\{token}&edit_version=2",
      alice,
    )
    assert_eq(reopened.code, 303)
    assert_eq(
      @collaboration.require_issue(
        pool,
        scope,
        @collaboration.IssueNumber::new(1L),
      ).status,
      "open",
    )
  })
}

///|
async test "issue description and comments accept 20000 CJK characters" {
  @web_testkit.with_repository_test_app((port, _, _, alice, _) => {
    let base = "/alice/demo/issues"
    let (_, form) = @web_testkit.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @web_testkit.extract_attr(
      form, "name=\"csrf_token\"", "value=\"",
    )
    let description = "章".repeat(20000)
    let comment = "節".repeat(20000)
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port,
      base,
      "csrf_token=\{csrf}&title=Long+description&description=" +
      @web_context.url_escape_path(description),
      alice,
    )
    assert_eq(created.code, 303)
    let detail = created.headers.get("location").unwrap()
    let (commented, _) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/comment",
      "csrf_token=\{csrf}&body=" + @web_context.url_escape_path(comment),
      alice,
    )
    assert_eq(commented.code, 303)
    let (_, page) = @web_testkit.http_get_path_with_cookie(port, detail, alice)
    assert_true(page.contains(description))
    assert_true(page.contains(comment))
  })
}

///|
async test "issue edit forms save changes and preserve validation and stale edit protection" {
  @web_testkit.with_repository_test_app((port, pool, _, alice, bob) => {
    let (_, form) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/new", alice,
    )
    let csrf = @web_testkit.extract_attr(
      form, "name=\"csrf_token\"", "value=\"",
    )
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues",
      "csrf_token=\{csrf}&title=Original&description=Original+description&assignee=0",
      alice,
    )
    assert_eq(created.code, 303)
    let (edit, html) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/1/edit", alice,
    )
    assert_eq(edit.code, 200)
    let action = @web_testkit.extract_attr(
      html, "<form class=\"form-stack mr-form\"", "action=\"",
    )
    assert_eq(action, "/alice/demo/issues/1/edit")
    let version = @web_testkit.extract_attr(
      html, "name=\"edit_version\"", "value=\"",
    )
    assert_eq(version, "1")
    let (forged, _) = @web_testkit.http_post_path_with_cookie(
      port,
      action,
      "edit_version=\{version}&title=Forged&assignee=0",
      alice,
    )
    assert_eq(forged.code, 403)
    let (denied, _) = @web_testkit.http_get_path_with_cookie(port, action, bob)
    assert_eq(denied.code, 404)
    let (saved, _) = @web_testkit.http_post_path_with_cookie(
      port,
      action,
      "csrf_token=\{csrf}&edit_version=\{version}&title=Edited+issue&description=Edited+description&assignee=1",
      alice,
    )
    assert_eq(saved.code, 303)
    assert_eq(saved.headers.get("location"), Some("/alice/demo/issues/1"))
    let scope = @repository.repository_scope(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      { owner: "alice", name: "demo", },
    )
    let issue = @collaboration.require_issue(
      pool,
      scope,
      @collaboration.IssueNumber::new(1L),
    )
    assert_eq(issue.title, "Edited issue")
    assert_eq(issue.description, "Edited description")
    assert_eq(issue.assignee_id, Some(@domain.UserId::new(1L)))
    assert_eq(issue.edit_version.0, 2L)
    let (_, reopened) = @web_testkit.http_get_path_with_cookie(
      port, action, alice,
    )
    assert_eq(
      @web_testkit.extract_attr(reopened, "name=\"title\"", "value=\""),
      "Edited issue",
    )
    assert_true(reopened.contains(">Edited description</textarea>"))
    assert_eq(
      @web_testkit.extract_attr(reopened, "name=\"edit_version\"", "value=\""),
      "2",
    )
    let (invalid, invalid_html) = @web_testkit.http_post_path_with_cookie(
      port,
      action,
      "csrf_token=\{csrf}&edit_version=2&title=+&description=Keep+my+draft&assignee=0",
      alice,
    )
    assert_eq(invalid.code, 400)
    assert_true(invalid_html.contains("title must be 1-200 characters"))
    assert_true(invalid_html.contains(">Keep my draft</textarea>"))
    let (stale, stale_html) = @web_testkit.http_post_path_with_cookie(
      port,
      action,
      "csrf_token=\{csrf}&edit_version=\{version}&title=Stale+title&description=Stale+draft&assignee=0",
      alice,
    )
    assert_eq(stale.code, 400)
    assert_true(stale_html.contains("this issue changed; reload before saving"))
    assert_true(stale_html.contains(">Stale draft</textarea>"))
    assert_eq(
      @web_testkit.extract_attr(stale_html, "name=\"edit_version\"", "value=\""),
      version,
    )
    let issue = @collaboration.require_issue(
      pool,
      scope,
      @collaboration.IssueNumber::new(1L),
    )
    assert_eq(issue.title, "Edited issue")
    assert_eq(issue.description, "Edited description")
    assert_eq(issue.assignee_id, Some(@domain.UserId::new(1L)))
    assert_eq(issue.edit_version.0, 2L)
  })
}

///|
async test "issue descriptions and comments link references in their own repository" {
  @web_testkit.with_repository_test_app((port, _, _, alice, _) => {
    let (_, form) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/new", alice,
    )
    let csrf = @web_testkit.extract_attr(
      form, "name=\"csrf_token\"", "value=\"",
    )
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues",
      "csrf_token=\{csrf}&title=References&description=See+%2334+and+%2112&assignee=0",
      alice,
    )
    assert_eq(created.code, 303)
    let (commented, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/issues/1/comment",
      "csrf_token=\{csrf}&body=Related+%2356+and+%2178",
      alice,
    )
    assert_eq(commented.code, 303)
    let (detail, html) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/1", alice,
    )
    assert_eq(detail.code, 200)
    for
      path in [
        "issues/34", "merge-requests/12", "issues/56", "merge-requests/78",
      ] {
      assert_true(html.contains("href=\"/alice/demo/\{path}\""), msg=path)
    }
  })
}

///|
async test "issue discussion pagination excludes creation activity before counting pages" {
  @web_testkit.with_repository_test_app((port, pool, _, cookie, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let number = @collaboration.create_issue(
      pool,
      scope,
      actor,
      "Discussion pages",
      "",
      None,
    )
    let issue = @collaboration.require_issue(pool, scope, number)
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE issue SET created_at = '2020-01-02 03:04:05' WHERE id = ?",
          params=[issue.id],
        ),
      )
    })
    let base = "/alice/demo/issues/\{number}"
    for i = 1; i <= 51; i = i + 1 {
      ignore(
        @collaboration.mutate_issue(
          pool,
          scope,
          actor,
          issue.number,
          Comment(CommentBody("Discussion entry \{i}.")),
        ),
      )
      if i == 50 {
        let (response, html) = @web_testkit.http_get_path_with_cookie(
          port, base, cookie,
        )
        assert_eq(response.code, 200)
        assert_true(html.contains("datetime=\"2020-01-02T03:04:05Z\""))
        assert_true(html.contains("Discussion entry 1."))
        assert_true(html.contains("Discussion entry 50."))
        assert_false(html.contains("Older activity"))
      }
    }
    let (_, first) = @web_testkit.http_get_path_with_cookie(port, base, cookie)
    assert_true(first.contains("Discussion entry 51."))
    assert_false(first.contains("Discussion entry 1."))
    assert_true(first.contains("Older activity"))
    let (response, second) = @web_testkit.http_get_path_with_cookie(
      port,
      base + "?page=2",
      cookie,
    )
    assert_eq(response.code, 200)
    assert_true(second.contains("Discussion entry 1."))
    assert_false(second.contains("Discussion entry 2."))
    assert_false(second.contains(">opened</span>"))
    assert_false(second.contains("Older activity"))
    assert_true(second.contains("Newer activity"))
    let history = @collaboration.list_issue_activity(pool, issue, 2L)
    assert_eq(history.map(item => item.kind), ["comment", "opened"])
  })
}
