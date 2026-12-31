///|
async test "MR checks view renders acceptance reports for current comparison, escapes plain text, and never reuses stale green after new commit" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, ci_annotations_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let head1 = @test_support.merge_test_commit(
      dir,
      "feature",
      base,
      "v1\n",
      preserve_files=true,
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Acceptance UI", "", "feature", "master", false,
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let coordinator = @runtime.Coordinator::new(pool)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "acceptance-ui",
        "a".repeat(64),
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let lease = "b".repeat(64)
    let claimed = coordinator
      .claim("a".repeat(64), {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "d".repeat(32),
        attempt_token: lease,
        runner_os: None,
        environments: None,
      })
      .unwrap()
    let attempt_id = @runtime.parse_attempt_id(claimed.attempt_id)
    let execution = "e".repeat(32)
    ignore(coordinator.start(attempt_id, lease, 1, execution_id=execution))
    ignore(
      coordinator.update_step(attempt_id, lease, {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    let body =
      $|{"version":1,"execution_id":"\{execution}","step_id":"check","report":{"version":1,"suite":"office.export","profile":"linux-x64.v1","candidate_sha":"\{claimed.commit_sha}","checks":[{"id":"formula.ok","kind":"assertion","actual":true,"expected":true},{"id":"audit.gap","kind":"unavailable","reason":"<script>alert(1)</script> timeout"}]}}
    let outcome = coordinator.write_acceptance_report(
      attempt_id, lease, "office.export", body,
    )
    assert_true(outcome.created)
    assert_eq(outcome.response.summary_status, "incomplete")

    // Checks tab displays the acceptance report and HTML-escapes the reason text.
    let checks_url = "/alice/demo/merge-requests/\{mr.number}?tab=checks"
    let (resp, html) = @http_test.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_eq(resp.code, 200)
    assert_true(html.contains("mr-acceptance-reports"))
    assert_true(html.contains("office.export"))
    assert_true(html.contains("formula.ok"))
    assert_true(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
    assert_false(html.contains("<script>alert(1)</script>"))

    // Pushing a new commit advances the MR comparison: old acceptance report must NOT carry over!
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature",
        head1,
        "v2\n",
        preserve_files=true,
      ),
    )
    ignore(@collaboration.refresh_merge_request(pool, scope, dir, mr))
    let (after_resp, after_html) = @http_test.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_eq(after_resp.code, 200)
    assert_false(after_html.contains("mr-acceptance-reports"))
  })
}
