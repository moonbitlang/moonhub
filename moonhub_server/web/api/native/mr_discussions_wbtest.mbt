///|
async test "MR discussion API and browser enforce scopes state versions and CSRF" {
  @web_testkit.with_repository_test_app((port, pool, root, cookie, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let write = @identity.create_access_token(pool, alice, "author", "write", 1)
    let read = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let contributor_token = @identity.create_access_token(
      pool, bob, "member", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "threads", base, "first\n"))
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Threads", "", "threads", "master", false,
    )
    @collaboration.submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr.number,
      {
        head_sha: mr.head_sha.unwrap(),
        target: mr.target,
        merge_base_sha: mr.merge_base_sha.unwrap(),
        check_generation: mr.check_generation,
      },
      RequestChanges("Review concern"),
    )
    let id = @collaboration.list_merge_discussions(pool, scope, alice, mr, 1L)[0].id.to_string()
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))
    let path = "/repos/alice/demo/mrs/1"
    let (listed, result) = @web_testkit.api_request(
      port,
      path + "/discussions",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(listed, 200)
    assert_true(
      result
      is {
        "items": Array(
          [
            {
              "id": String(value),
              "state_version": String("1"),
              "resolved": False,
              ..
            },
          ],
        ),
        "unresolved_count": String("1"),
        ..
      } &&
      value == id,
    )
    let (denied, _) = @web_testkit.api_request(
      port,
      path + "/reply",
      read,
      Some({ "discussion": id, "body": "Denied" }),
      prefix="/-/api/v1",
    )
    assert_eq(denied, 403)
    let (denied, _) = @web_testkit.api_request(
      port,
      path + "/resolve-discussion",
      contributor_token,
      Some({ "discussion": id, "state_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(denied, 403)
    let (invalid, _) = @web_testkit.api_request(
      port,
      path + "/reply",
      write,
      Some({ "discussion": id, "body": " " }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    let (invalid, _) = @web_testkit.api_request(
      port,
      path + "/reply",
      write,
      Some({ "discussion": id, "body": "Reply", "version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    let (missing, _) = @web_testkit.api_request(
      port,
      path + "/reply",
      write,
      Some({ "discussion": "9223372036854775807", "body": "Reply" }),
      prefix="/-/api/v1",
    )
    assert_eq(missing, 404)
    let (replied, result) = @web_testkit.api_request(
      port,
      path + "/reply",
      contributor_token,
      Some({ "discussion": id, "body": "First reply" }),
      prefix="/-/api/v1",
    )
    assert_eq(replied, 200)
    assert_true(
      result is { "discussion": { "reply_count": String("1"), .. }, .. },
    )
    let (resolved, result) = @web_testkit.api_request(
      port,
      path + "/resolve-discussion",
      write,
      Some({ "discussion": id, "state_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(resolved, 200)
    assert_true(
      result
      is {
        "discussion": { "resolved": True, "state_version": String("2"), .. },
        ..
      },
    )
    let (stale, error) = @web_testkit.api_request(
      port,
      path + "/reopen-discussion",
      write,
      Some({ "discussion": id, "state_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(stale, 400)
    assert_true(
      error is { "error": { "code": String("stale_version"), .. }, .. },
    )
    let (_, result) = @web_testkit.api_request(
      port,
      path + "/discussions?filter=unresolved",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      result is { "items": Array([]), "unresolved_count": String("0"), .. },
    )
    let route = "/alice/demo/merge-requests/1"
    let (_, html) = @web_testkit.http_get_path_with_cookie(port, route, cookie)
    assert_true(html.contains("Reopen discussion"))
    assert_true(html.contains("First reply"))
    let token = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let (csrf, _) = @web_testkit.http_post_path_with_cookie(
      port,
      route + "/reply",
      "discussion=\{id}&body=Blocked",
      cookie,
    )
    assert_eq(csrf.code, 403)
    let (reopened, _) = @web_testkit.http_post_path_with_cookie(
      port,
      route + "/reopen-discussion",
      "csrf_token=\{token}&discussion=\{id}&state_version=2",
      cookie,
    )
    assert_eq(reopened.code, 303)
    assert_true(
      reopened.headers
      .get("location")
      .unwrap_or("")
      .contains("discussion=" + id),
    )
    ignore(@test_support.merge_test_commit(dir, "threads", base, "second\n"))
    let latest = @collaboration.refresh_merge_request(pool, scope, dir, mr)
    assert_eq(latest.head_sha, Some(@gitops.branch_sha(dir, "threads")))
    let (replied, _) = @web_testkit.http_post_path_with_cookie(
      port,
      route + "/reply",
      "csrf_token=\{token}&discussion=\{id}&body=%3Cscript%3Eold%3C%2Fscript%3E",
      cookie,
    )
    assert_eq(replied.code, 303)
    let (_, html) = @web_testkit.http_get_path_with_cookie(
      port,
      route + "?discussion=" + id,
      cookie,
    )
    assert_true(html.contains("&lt;script&gt;old&lt;/script&gt;"))
    assert_false(html.contains("<script>old</script>"))
    assert_true(html.contains("Resolve discussion"))
    let (_, result) = @web_testkit.api_request(
      port,
      path + "/discussions?discussion=" + id,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      result
      is {
        "discussion": {
          "state_version": String("3"),
          "reply_count": String("2"),
          ..
        },
        "has_more": False,
        ..
      },
    )
    let (invalid, _) = @web_testkit.api_request(
      port,
      path + "/discussions?filter=bad",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    let (invalid, _) = @web_testkit.api_request(
      port,
      path + "/discussions?discussion=" + id + "&page=0",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    let thread_id = @web_context.positive_resource_number(id)
    for i in 0..<49 {
      ignore(
        @collaboration.reply_merge_discussion(
          pool,
          scope,
          alice,
          latest,
          thread_id,
          "Page reply \{i}",
        ),
      )
    }
    let (replied, _) = @web_testkit.http_post_path_with_cookie(
      port,
      route + "/reply",
      "csrf_token=\{token}&discussion=\{id}&body=Last%20page%20reply",
      cookie,
    )
    assert_eq(replied.code, 303)
    let location = replied.headers.get("location").unwrap_or("")
    assert_true(location.contains("discussion_page=2&comment="))
    let (_, page_html) = @web_testkit.http_get_path_with_cookie(
      port,
      route + "?discussion=" + id + "&discussion_page=2",
      cookie,
    )
    assert_true(page_html.contains("Last page reply"))
    assert_true(page_html.contains("&amp;discussion_page=1#discussion-" + id))
    let (_, overview) = @web_testkit.http_get_path_with_cookie(
      port, route, cookie,
    )
    assert_true(overview.contains("View all 52 replies"))
    assert_true(overview.contains("&amp;comment="))
    let (_, result) = @web_testkit.api_request(
      port,
      path + "/discussions?discussion=" + id + "&page=2",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      result
      is {
        "discussion": { "replies": Array(replies), .. },
        "has_more": False,
        ..
      } &&
      replies.length() == 2,
    )
    let last = @collaboration.merge_discussion(
        pool,
        scope,
        alice,
        latest,
        thread_id,
        page=2L,
      ).replies[1]
    let target = "\{route}?discussion=\{id}&comment=\{last.id.to_string()}"
    let (target_status, target_html) = @web_testkit.http_get_path_with_cookie(
      port, target, cookie,
    )
    assert_eq(target_status.code, 200)
    assert_true(target_html.contains("Last page reply"))
    for action in ["delete-comment", "restore-comment"] {
      let (changed, _) = @web_testkit.http_post_path_with_cookie(
        port,
        route + "/" + action,
        "csrf_token=\{token}&discussion=\{id}&comment=\{last.id.to_string()}&version=1",
        cookie,
      )
      assert_eq(changed.code, 303)
      let location = changed.headers.get("location").unwrap_or("")
      assert_true(
        location.contains(
          "discussion_page=2&comment=" +
          last.id.to_string() +
          "#comment-" +
          last.id.to_string(),
        ),
      )
      let (landed, html) = @web_testkit.http_get_path_with_cookie(
        port,
        location.split("#").next().unwrap().to_owned(),
        cookie,
      )
      assert_eq(landed.code, 200)
      assert_true(html.contains("id=\"comment-\{last.id.to_string()}\""))
      if action == "delete-comment" {
        assert_true(html.contains("Restore comment"))
      }
    }
    let (cross_thread, _) = @web_testkit.http_get_path_with_cookie(
      port,
      "\{route}?discussion=\{id}&comment=9223372036854775807",
      cookie,
    )
    assert_eq(cross_thread.code, 404)
  })
}

///|
async test "discussion previews bound escaped multibyte list responses and retain complete details" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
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
      @collaboration.submit_merge_comment(pool, alice, mr, body)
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
    let (status, result) = @web_testkit.api_request(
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
    let (_, detail) = @web_testkit.api_request(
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
