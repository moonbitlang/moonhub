///|
async test "anonymous structured commit diffs enforce repository visibility" {
  @web_testkit.with_server(
    @page_test.pages(browser_pages),
    (port, pool, _) => {
      let commit = @gitops.run_git(
          @web_testkit.test_repo_root + "/alice/demo.git",
          ["rev-parse", "master"],
        )
        .trim()
        .to_owned()
      let path = "/alice/demo/commit/\{commit}/diff?fixed=1"
      assert_eq(@http_test.http_get_path(port, path).0.code, 404)
      {
        let _ = @db_test.publish_demo(pool)
      }
      let (response, body) = @http_test.http_get_path(port, path)
      assert_eq(response.code, 200, msg=body)
      assert_eq(response.headers.get("cache-control"), Some("no-store"))
      assert_true(body.contains("README.md"))
    },
    configure=_ => {
      [@moonback.Config::custom(@web_context.diff_enabled_key, true)]
    },
  )
}
