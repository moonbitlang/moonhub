///|
async test "release conflicts preserve the draft form and release detail" {
  @repo_test.with_repository_test_app(@page_test.pages(release_pages), (
    port,
    _,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let base = "/alice/demo/releases"
    let (_, form) = @http_test.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let fields = "csrf_token=\{csrf}&tag=v1.0.0&target=master&title=Example&body=%3Cnotes%3E"
    let (created, _) = @http_test.http_post_path_with_cookie(
      port, base, fields, alice,
    )
    assert_eq(created.code, 303)
    let (duplicate, draft) = @http_test.http_post_path_with_cookie(
      port, base, fields, alice,
    )
    assert_eq(duplicate.code, 409)
    assert_true(draft.contains("release tag already exists"))
    assert_true(draft.contains("value=\"v1.0.0\""))
    assert_true(draft.contains("&lt;notes&gt;</textarea>"))
    let detail = created.headers.get("location").unwrap()
    let (_, saved) = @http_test.http_get_path_with_cookie(port, detail, alice)
    let publish_csrf = @http_test.extract_attr(
      saved, "name=\"csrf_token\"", "value=\"",
    )
    let dir = repo.git_dir(root)
    let tree = @gitops.merge_git(dir, ["rev-parse", "master^{tree}"])
      .trim()
      .to_owned()
    let different_commit = @gitops.merge_git(dir, [
        "commit-tree", tree, "-m", "Different release target",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(dir, [
        "update-ref", "refs/tags/v1.0.0", different_commit,
      ]),
    )
    let (conflict, current) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/publish",
      "csrf_token=" + publish_csrf,
      alice,
    )
    assert_eq(conflict.code, 409)
    assert_true(current.contains("release tag points to a different commit"))
    assert_true(current.contains("Publish release"))
    let notes = "发行说明".repeat(2000)
    let (chinese, _) = @http_test.http_post_path_with_cookie(
      port,
      base,
      "csrf_token=\{csrf}&tag=v2.0.0&target=master&title=Localized&body=" +
      @web_context.url_escape_path(notes),
      alice,
    )
    assert_eq(chinese.code, 303)
    let (_, localized) = @http_test.http_get_path_with_cookie(
      port,
      chinese.headers.get("location").unwrap(),
      alice,
    )
    assert_true(localized.contains(notes))
  })
}
