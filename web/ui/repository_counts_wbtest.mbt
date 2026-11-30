///|
async fn assert_repository_tab_counts(
  client : @http.Client,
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
    let response = client.get(path, extra_headers=headers)
    let body = client.read_all().text()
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
  @web_testkit.with_repository_test_app((port, pool, _, alice, bob) => {
    let client = @http.Client("http://127.0.0.1:\{port}")
    defer client.close()
    let repo = "/alice/demo"
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((0, 0)))
    pool.with_client(client => {
      client.batch_execute(
        (
          #|WITH RECURSIVE numbers(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM numbers WHERE n < 53)
          #|INSERT INTO issue (repository_id, number, author_id, title, status)
          #|SELECT 1, n, 1, 'Fixture issue ' || n, CASE WHEN n = 53 THEN 'closed' ELSE 'open' END FROM numbers;
          #|WITH RECURSIVE numbers(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM numbers WHERE n < 55)
          #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch, draft, status)
          #|SELECT 1, n, 1, 'Fixture PR ' || n, 'feature-' || n, 'master', n = 53,
          #|  CASE n WHEN 54 THEN 'closed' WHEN 55 THEN 'merged' ELSE 'open' END FROM numbers;
          #|INSERT INTO issue (repository_id, number, author_id, title) VALUES (2, 1, 1, 'Other repository issue');
          #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch)
          #|VALUES (2, 1, 1, 'Other repository PR', 'feature', 'master');
        ),
      )
    })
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
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE repository SET visibility = 'public' WHERE id = 1",
        ),
      )
    })
    assert_repository_tab_counts(client, repo, None, 200, Some((52, 53)))
  })
}

///|
async test "repository navigation refreshes counts after issue and pull request state changes" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, _) => {
    let client = @http.Client("http://127.0.0.1:\{port}")
    defer client.close()
    let repo = "/alice/demo"
    let post = async fn(path : String, form : String) {
      let (response, body) = @web_testkit.http_post_path_with_cookie(
        port,
        repo + path,
        form,
        alice,
      )
      assert_eq(response.code, 303, msg=body)
    }
    let (_, issue_form) = @web_testkit.http_get_path_with_cookie(
      port,
      repo + "/issues/new",
      alice,
    )
    let issue_token = @web_testkit.extract_attr(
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
    let (_, pr_form) = @web_testkit.http_get_path_with_cookie(
      port,
      repo + "/merge-requests/new",
      alice,
    )
    let pr_token = @web_testkit.extract_attr(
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
    post("/merge-requests/1/ready", "csrf_token=\{pr_token}&edit_version=3")
    post("/merge-requests/1/merge", "csrf_token=\{pr_token}&version=1")
    assert_true(@collaboration.run_next_merge_job(pool, root))
    assert_repository_tab_counts(client, repo, Some(alice), 200, Some((1, 0)))
  })
}
