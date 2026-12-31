///|
async fn assert_repository_tab_counts(
  client : @http.ClientConnection,
  path : String,
  cookie : @http.Cookie?,
  status : Int32,
  counts : (Int32, Int32)?,
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  if cookie is Some(cookie) {
    headers.set("Cookie", "\{cookie.name}=\{cookie.value}")
  }
  for spa in [false, true] {
    if spa {
      headers.set("Accept", "application/vnd.moonhub.page+json")
    }
    let response = client
      ..request(Get, path, extra_headers=headers)
      .end_request()
    let body = client.text.read_all()
    assert_eq(response.code, status, msg=path)
    let nodes = if spa {
      let page : @spa.Page = @json.from_json(@json.parse(body))
      page.body
    } else {
      let page = @spa.parse_page(body)
      guard page.body
        .iter()
        .find_first(node => {
          node is @spa.Element("div", attrs, _) &&
          attrs.contains(("id", "moonhub-page"))
        })
        is Some(@spa.Element(_, _, nodes)) else {
        fail("missing server-rendered page")
      }
      nodes
    }
    let navigation = nodes
      .iter()
      .find_first(node => {
        node is @spa.Element("nav", attrs, _) &&
        attrs.contains(("aria-label", "Repository navigation"))
      })
    guard counts is Some((issues, pull_requests)) else {
      assert_eq(navigation, None)
      continue
    }
    guard navigation is Some(@spa.Element(_, _, tabs)) else {
      fail("missing repository navigation")
    }
    for
      (label, count, noun) in [
        ("Issues", issues, "issue"),
        ("Pull requests", pull_requests, "pull request"),
      ] {
      guard tabs
        .iter()
        .find_first(tab => {
          tab is @spa.Element("a", attrs, _) &&
          attrs.contains(("aria-label", label))
        })
        is Some(@spa.Element(_, attrs, children)) else {
        fail("missing \{label} tab")
      }
      let description = attrs
        .iter()
        .find_first(attr => attr.0 == "aria-description")
      let badges = children
        .iter()
        .filter(node => {
          node is @spa.Element("span", attrs, _) &&
          attrs.contains(("class", "count-badge"))
        })
        .collect()
      if count == 0 {
        assert_eq(description, None)
        assert_true(badges.is_empty())
      } else {
        let suffix = if count == 1 { "" } else { "s" }
        assert_eq(
          description,
          Some(("aria-description", "\{count} open \{noun}\{suffix}")),
        )
        assert_eq(badges, [
          @spa.Element(
            "span",
            [("class", "count-badge"), ("aria-hidden", "true")],
            [@spa.Text(count.to_string())],
          ),
        ])
        assert_true(children[children.length() - 1] == badges[0])
      }
    }
  }
}

///|
async test "repository navigation counts all open rows independently of pagination and read filters" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let repo = "/alice/demo"
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((0, 0)))
    @db_test.seed_repository_issues(pool)
    for
      path in [
        "/issues?page=2", "/issues?status=closed&assigned=me&q=missing", "/merge-requests?page=2",
        "/merge-requests?status=merged&mine=reviews&q=missing",
      ] {
      assert_repository_tab_counts(
        client,
        repo + path,
        Some(alice),
        200,
        Some((52, 53)),
      )
    }
    assert_repository_tab_counts(client, repo, None, 404, None)
    assert_repository_tab_counts(client, repo, Some(bob), 404, None)
    ignore(@db_test.make_repository_public(pool))
    assert_repository_tab_counts(client, repo, None, 200, Some((52, 53)))
  })
}

///|
async test "repository navigation refreshes counts after issue and pull request state changes" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice = sessions.alice
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let repo = "/alice/demo"
    let post = async fn(path : String, form : String) {
      let (response, body) = @http_test.http_post_path_with_cookie(
        port,
        repo + path,
        form,
        alice,
      )
      assert_eq(response.code, 303, msg=body)
    }
    let (_, issue_form) = @http_test.http_get_path_with_cookie(
      port,
      repo + "/issues/new",
      alice,
    )
    let issue_token = @http_test.extract_attr(
      issue_form, "name=\"csrf_token\"", "value=\"",
    )
    post("/issues", "csrf_token=\{issue_token}&title=New+issue")
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((1, 0)))
    post("/issues/1/close", "csrf_token=\{issue_token}&edit_version=1")
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((0, 0)))
    post("/issues/1/reopen", "csrf_token=\{issue_token}&edit_version=2")
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((1, 0)))

    let git_dir = root + repo + ".git"
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "feature",
        @gitops.branch_sha(git_dir, "master"),
        "counts\n",
      ),
    )
    let (_, pr_form) = @http_test.http_get_path_with_cookie(
      port,
      repo + "/merge-requests/new",
      alice,
    )
    let pr_token = @http_test.extract_attr(
      pr_form, "name=\"csrf_token\"", "value=\"",
    )
    post(
      "/merge-requests",
      "csrf_token=\{pr_token}&title=Draft+PR&source=feature&target=master&draft=on",
    )
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((1, 1)))
    post("/merge-requests/1/close", "csrf_token=\{pr_token}&edit_version=1")
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((1, 0)))
    post("/merge-requests/1/reopen", "csrf_token=\{pr_token}&edit_version=2")
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((1, 1)))
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let draft = @collaboration.require_merge_request(pool, scope, 1L)
    post(
      "/merge-requests/1/ready",
      "csrf_token=\{pr_token}&head_sha=\{draft.head_sha.unwrap()}&base_sha=\{draft.merge_base_sha.unwrap()}&target=master&check_generation=\{draft.check_generation}&edit_version=\{draft.edit_version}",
    )
    let pr = @collaboration.require_merge_request(pool, scope, 1L)
    post(
      "/merge-requests/1/merge",
      "csrf_token=\{pr_token}&head_sha=\{pr.head_sha.unwrap()}&base_sha=\{pr.merge_base_sha.unwrap()}&target=master&target_sha=\{pr.target_sha.unwrap()}&check_generation=\{pr.check_generation}&edit_version=\{pr.edit_version}",
    )
    assert_true(@collaboration.run_next_merge_job(pool, root))
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((1, 0)))
  })
}
