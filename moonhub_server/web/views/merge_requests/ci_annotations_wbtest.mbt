///|
let ci_annotations_workflow : String =
  #|name: MoonBit CI
  #|on: pull_request
  #|jobs:
  #|  build:
  #|    name: MoonBit Check
  #|    runs-on: [self-hosted, linux]
  #|    timeout-minutes: 1
  #|    steps:
  #|      - id: check
  #|        run: echo fixture

///|
async test "MR changes view surfaces persisted CI check annotations inline and safely escapes payloads" {
  let executor = @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
  @repo_test.with_repository_test_app(
    @page_test.pages(merge_pages),
    (port, pool, root, sessions) => {
      let alice = sessions.alice
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let actor = @identity.active_user_by_name(pool, "alice")
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let base = @test_support.workflow_commit(dir, ci_annotations_workflow)
      ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
      ignore(
        @test_support.merge_test_commit(
          dir,
          "feature",
          base,
          "line 1\nline 2\nline 3\n",
          preserve_files=true,
        ),
      )
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "CI Diagnostics", "", "feature", "master", false,
      )
      let comparison = @collaboration.current_comparison(mr)
      assert_eq(
        @collaboration.merge_check_annotations(pool, scope, mr, comparison).length(),
        0,
      )
      let changes_url = "/alice/demo/merge-requests/1?tab=changes"
      let (before_resp, before_html) = @http_test.http_get_path_with_cookie(
        port, changes_url, alice,
      )
      assert_eq(before_resp.code, 200)
      assert_false(before_html.contains("class=\"mr-ci-diagnostics\""))
      assert_true(@pipeline.run_next_merge_check(pool, root))
      let coordinator = @runtime.Coordinator::new(pool)
      ignore(
        coordinator.create_provider(
          @identity.active_user_by_name(pool, "admin"),
          "ci-annotations",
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
          request_id: "c".repeat(32),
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
      let report_json : Json = {
        "version": 1,
        "execution_id": execution,
        "report": {
          "revision": 1,
          "truncated": false,
          "entries": [
            {
              "step_id": "check",
              "summary": "",
              "annotations": [
                {
                  "severity": "warning",
                  "title": "MoonBit Warning [0002]",
                  "message": "Unused variable `x`",
                  "file": "./README.md",
                  "line": 1,
                  "end_line": 1,
                  "column": 3,
                  "end_column": 4,
                },
                {
                  "severity": "error",
                  "title": "MoonBit Error [4014]",
                  "message": "Expr Type Mismatch <script>alert(1)</script>",
                  "file": "/README.md",
                  "line": 2,
                  "end_line": 2,
                  "column": 5,
                  "end_column": 10,
                },
                {
                  "severity": "notice",
                  "title": "Build note",
                  "message": "General run diagnostic",
                  "file": "",
                  "line": 0,
                  "end_line": 0,
                  "column": 0,
                  "end_column": 0,
                },
              ],
            },
          ],
        },
      }
      ignore(
        coordinator.write_report(
          attempt_id,
          lease,
          @json.from_json(report_json),
        ),
      )
      let annotations = @collaboration.merge_check_annotations(
        pool, scope, mr, comparison,
      )
      assert_eq(annotations.length(), 3)
      assert_eq(annotations[0].severity, "error")
      assert_eq(annotations[0].file, "README.md")
      assert_eq(annotations[0].line, 2)
      assert_eq(annotations[0].workflow, "MoonBit CI")
      assert_eq(annotations[0].job_name, "MoonBit Check")
      assert_eq(annotations[1].severity, "warning")
      assert_eq(annotations[1].file, "README.md")
      assert_eq(annotations[1].line, 1)
      assert_eq(annotations[2].severity, "notice")
      assert_eq(annotations[2].file, "")
      let (after_resp, after_html) = @http_test.http_get_path_with_cookie(
        port, changes_url, alice,
      )
      assert_eq(after_resp.code, 200)
      assert_true(after_html.contains("<section class=\"mr-ci-diagnostics\""))
      assert_true(after_html.contains("1 error, 1 warning"))
      assert_true(after_html.contains("MoonBit CI / MoonBit Check"))
      let expected_job_link = "/alice/demo/pipelines/\{annotations[0].run_number.to_string()}?job=\{annotations[0].job_id.to_string()}#job-\{annotations[0].job_id.to_string()}"
      assert_true(after_html.contains(expected_job_link))
      assert_true(after_html.contains("data-ci-annotations=\""))
      assert_true(after_html.contains("MoonBit Error [4014]"))
      assert_true(after_html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
      assert_false(after_html.contains("<script>alert(1)</script>"))
      let file_id = @http_test.extract_attr(
        after_html, "&amp;file_id=", "&amp;file_id=",
      )
      let file_id_clean = match file_id.split("&").collect() {
        [id, ..] => id.to_owned()
        [] => ""
      }
      assert_false(file_id_clean.is_empty())
      let (file_resp, file_html) = @http_test.http_get_path_with_cookie(
        port,
        changes_url + "&file_id=" + file_id_clean,
        alice,
      )
      assert_eq(file_resp.code, 200)
      assert_true(file_html.contains("structured-ci-file-diagnostics"))
      assert_true(file_html.contains("line 2"))
      assert_false(file_html.contains("<script>alert(1)</script>"))
    },
    moondiff=true,
    diff_executor=executor,
  )
}
