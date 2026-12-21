///|
async test "pipeline pages list runs, show jobs, and cancel with CSRF" {
  @test_support.with_git_test_repo((root, _) => {
    @web_testkit.with_ssh_settings_app(
      (port, pool, alice, _, _) => {
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        ignore(
          @test_support.workflow_commit(
            repo.git_dir(root),
            @test_support.single_job_workflow,
          ),
        )
        let run = @pipeline.create_run(
          pool,
          root,
          @identity.active_user_by_name(pool, "alice"),
          repo,
          "pipeline",
          ".github/workflows/build.yml",
        )
        let (list_response, list_body) = @web_testkit.http_get_path_with_cookie(
          port, "/alice/demo/pipelines", alice,
        )
        assert_eq(list_response.code, 200)
        assert_true(list_body.contains("Actions"))
        assert_true(list_body.contains("/alice/demo/pipelines/1"))
        let (detail_response, detail_body) = @web_testkit.http_get_path_with_cookie(
          port, "/alice/demo/pipelines/1", alice,
        )
        assert_eq(detail_response.code, 200)
        assert_true(detail_body.contains("Protocol fixture"))
        assert_true(detail_body.contains("build"))
        assert_true(detail_body.contains("name=\"csrf_token\""))
        let csrf = @web_testkit.extract_attr(
          detail_body, "name=\"csrf_token\"", "value=\"",
        )
        let (cancel_response, _) = @web_testkit.http_post_path_with_cookie(
          port,
          "/alice/demo/pipelines/1/cancel",
          "csrf_token=" + csrf,
          alice,
        )
        assert_eq(cancel_response.code, 303)
        let conclusion = @runtime.get_run(
            pool,
            @identity.active_user_by_name(pool, "alice"),
            repo,
            run.number,
          ).state
        assert_true(conclusion is Completed(Cancelled))
      },
      repo_root=root,
    )
  })
}

///|
async test "site admins can create, pause, and revoke pipeline providers" {
  @web_testkit.with_ssh_settings_app((port, pool, _, _, admin_cookie) => {
    let (response, body) = @web_testkit.http_get_path_with_cookie(
      port, "/-/admin/pipelines/providers", admin_cookie,
    )
    assert_eq(response.code, 200)
    let csrf = @web_testkit.extract_attr(
      body, "name=\"csrf_token\"", "value=\"",
    )
    let (created_response, created_body) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/admin/pipelines/providers",
      "csrf_token=" +
      csrf +
      "&name=web-provider&labels=self-hosted%2Clinux&repositories=alice%2Fdemo",
      admin_cookie,
    )
    assert_eq(created_response.code, 200)
    assert_true(created_body.contains("Provider created"))
    assert_true(created_body.contains("web-provider"))
    let provider = @runtime.Coordinator::new(pool).list_providers(
        @identity.active_user_by_name(pool, "admin"),
      )[0]
    let (paused_response, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/admin/pipelines/providers/" + provider.id.to_string() + "/pause",
      "csrf_token=" + csrf + "&paused=1",
      admin_cookie,
    )
    assert_eq(paused_response.code, 303)
    assert_true(
      @runtime.Coordinator::new(pool).list_providers(
        @identity.active_user_by_name(pool, "admin"),
      )[0].paused,
    )
    let (revoked_response, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/admin/pipelines/providers/" + provider.id.to_string() + "/revoke",
      "csrf_token=" + csrf,
      admin_cookie,
    )
    assert_eq(revoked_response.code, 303)
    assert_true(
      @runtime.Coordinator::new(pool).list_providers(
        @identity.active_user_by_name(pool, "admin"),
      )[0].revoked,
    )
    ignore(
      @runtime.Coordinator::new(pool).create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "active-provider",
        "b".repeat(64),
        ["self-hosted", "linux"],
        [],
        scope=@runtime.ProviderScope::parse("all"),
      ),
    )
    let (listed_response, listed_body) = @web_testkit.http_get_path_with_cookie(
      port, "/-/admin/pipelines/providers", admin_cookie,
    )
    assert_eq(listed_response.code, 200)
    assert_true(
      listed_body.contains(
        "<details class=\"secondary-details revoked-provider-history\"><summary>Revoked providers (1)</summary>",
      ),
    )
    assert_true(listed_body.contains("web-provider"))
    assert_true(!listed_body.contains("aria-label=\"Configure web-provider\""))
    assert_true(
      listed_body.contains("aria-label=\"Configure active-provider\""),
    )
  })
}

///|
async test "pipeline polling uses browser authorization cursors and final log completion without page refresh" {
  @test_support.with_git_test_repo((root, _) => {
    @web_testkit.with_ssh_settings_app(
      (port, pool, cookie, bob, _) => {
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        ignore(
          @test_support.workflow_commit(
            repo.git_dir(root),
            @test_support.single_job_workflow,
          ),
        )
        let actor = @identity.active_user_by_name(pool, "alice")
        let run = @pipeline.create_run(
          pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
        )
        let coordinator = @runtime.Coordinator::new(pool)
        ignore(
          coordinator.create_provider(
            @identity.active_user_by_name(pool, "admin"),
            "logs",
            "a".repeat(64),
            ["self-hosted", "linux"],
            [repo],
          ),
        )
        let token = "b".repeat(64)
        let assignment = coordinator
          .claim("a".repeat(64), {
            environments: None,
            version: 1,
            runner_os: None,
            assignment_version: 20,
            capabilities: [
              "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
              "secrets", "reports", "containers",
            ],
            request_id: "c".repeat(32),
            attempt_token: token,
          })
          .unwrap()
        let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
        ignore(coordinator.start(attempt, token, 1))
        ignore(
          coordinator.append_log(attempt, token, {
            version: 1,
            sequence: "1",
            step_id: "check",
            stream: "stdout",
            text: "live logs\n",
          }),
        )
        let route = "/alice/demo/pipelines/" + run.number.to_string()
        let reader = @identity.create_access_token(
          pool, actor, "reader", "read", 1,
        )
        let native = "/repos/alice/demo/runs/" + run.number.to_string()
        let logs_path = route +
          "/live/attempts/" +
          assignment.attempt_id +
          "/logs"
        for
          old in [
            route + "/updates",
            route + "/attempts/" + assignment.attempt_id + "/logs",
          ] {
          let (removed, _) = @web_testkit.http_get_path_with_cookie(
            port, old, cookie,
          )
          assert_eq(removed.code, 404)
        }
        for endpoint in [route + "/live/updates", logs_path] {
          let (anonymous, _) = @web_testkit.http_get_path(port, endpoint)
          assert_eq(anonymous.code, 303)
          let (denied, _) = @web_testkit.http_get_path_with_cookie(
            port, endpoint, bob,
          )
          assert_eq(denied.code, 404)
        }
        for after in ["-1", "01", "1e3", "9223372036854775808"] {
          let (invalid, _) = @web_testkit.http_get_path_with_cookie(
            port,
            logs_path + "?after=" + after,
            cookie,
          )
          assert_eq(invalid.code, 400)
        }
        let other = @pipeline.create_run(
          pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
        )
        let (mismatched, _) = @web_testkit.http_get_path_with_cookie(
          port,
          "/alice/demo/pipelines/" +
          other.number.to_string() +
          "/live/attempts/" +
          assignment.attempt_id +
          "/logs",
          cookie,
        )
        assert_eq(mismatched.code, 404)
        let mut cursor = "0"
        for completed in [false, true] {
          if completed {
            ignore(
              coordinator.complete(attempt, token, {
                version: 1,
                conclusion: "success",
                last_log_sequence: "1",
                outputs: Map([]),
              }),
            )
          }
          let (response, body) = @web_testkit.http_get_path_with_cookie(
            port, route, cookie,
          )
          assert_eq(response.code, 200)
          assert_eq(response.headers.get("refresh"), None)
          assert_true(
            body.contains("data-pipeline-job=\"" + assignment.job_id + "\""),
          )
          assert_true(
            body.contains("data-attempt-id=\"" + assignment.attempt_id + "\""),
          )
          assert_true(body.contains("href=\"/assets/pipeline-logs-"))
          assert_true(body.contains("live logs"))
          let (updates, json) = @web_testkit.http_get_path_with_cookie(
            port,
            route + "/live/updates",
            cookie,
          )
          assert_eq(updates.code, 200)
          assert_eq(updates.headers.get("cache-control"), Some("no-store"))
          guard @json.parse(json)
            is Object(
              {
                "deployment_signature": String(_),
                "run": { "status": String(state), .. },
                "jobs": Array(jobs),
                ..
              },
            ) else {
            fail("invalid run update")
          }
          let display = coordinator.read_display(actor, repo, run.number)
          guard @json.parse(json) is Object({ "display": Object(timing), .. }) else {
            fail("missing display timing")
          }
          assert_eq(
            timing.get("started_at_ms"),
            display.started_at_ms.map(n => ToJson::to_json(n)),
          )
          assert_eq(
            timing.get("finished_at_ms"),
            display.finished_at_ms.map(n => ToJson::to_json(n)),
          )
          assert_eq(display.completed, completed)
          assert_true(display.started_at_ms is Some(_))
          assert_eq(display.finished_at_ms is Some(_), completed)
          assert_true(
            body.contains(
              "data-start-ms=\"" +
              display.started_at_ms.unwrap().to_string() +
              "\"",
            ),
          )
          assert_true(
            body.contains(
              "data-finish-ms=\"" +
              display.finished_at_ms.map(n => n.to_string()).unwrap_or("") +
              "\"",
            ),
          )
          assert_eq(state, if completed { "completed" } else { "running" })
          assert_eq(jobs.length(), 1)
          guard jobs[0]
            is Object(
              {
                "id": String(job_id),
                "report_revision": String(_),
                "reason": String(_),
                "display": { "id": String(display_id), .. },
                "job": { "attempt_id": String(attempt_id), .. },
                ..
              },
            ) else {
            fail("numeric IDs leaked into browser JSON")
          }
          let (code, detail) = @web_testkit.api_request(
            port,
            native,
            reader,
            None,
            prefix="/-/api/v1",
          )
          assert_eq(code, 200)
          guard detail is { "jobs": Array([expected]), .. } &&
            jobs[0] is Object(fields) else {
            fail("missing job detail")
          }
          assert_true(fields.get("job") == Some(expected))
          assert_false(fields.contains("steps"))
          assert_eq(display_id, job_id)
          assert_eq(job_id, assignment.job_id)
          assert_eq(attempt_id, assignment.attempt_id)
          let (history_code, history) = @web_testkit.api_request(
            port,
            "/repos/alice/demo/actions/workflows/build.yml/runs",
            reader,
            None,
            prefix="/api/v3",
          )
          assert_eq(history_code, 200)
          guard history
            is {
              "total_count": Number(total, ..),
              "workflow_runs": [
                { "status": "queued", "conclusion": Null, .. },
                {
                  "id": Number(id, ..),
                  "run_attempt": Number(_, ..),
                  "record_number": Number(record, ..),
                  "status": String(status),
                  "conclusion": conclusion,
                  ..
                },
              ],
              ..
            } else {
            fail("invalid workflow history")
          }
          assert_eq(total, 2.0)
          assert_eq(id, run.public_id.0.to_double())
          assert_eq(record, run.number.0.to_double())
          assert_eq(status, if completed { "completed" } else { "in_progress" })
          assert_eq(
            conclusion,
            if completed {
              Json("success")
            } else {
              Json::null()
            },
          )
          for view in ["compact", "full"] {
            let (code, page) = @web_testkit.api_request(
              port,
              "/repos/alice/demo/runs?view=" + view,
              reader,
              None,
              prefix="/-/api/v1",
            )
            assert_eq(code, 200)
            guard page is { "items": [_, Object(item)], "has_more": False, .. } else {
              fail("invalid run page")
            }
            assert_eq(item.get("number"), Some(Json(run.number.to_string())))
            assert_eq(item.contains("context"), view == "full")
          }
          let (logs, json) = @web_testkit.http_get_path_with_cookie(
            port,
            logs_path + "?after=" + cursor,
            cookie,
          )
          let (log_code, page) = @web_testkit.api_request(
            port,
            native + "/logs/" + assignment.attempt_id + "?after=" + cursor,
            reader,
            None,
            prefix="/-/api/v1",
          )
          assert_eq(log_code, 200)
          assert_true(page == @json.parse(json))
          assert_eq(logs.code, 200)
          assert_eq(logs.headers.get("cache-control"), Some("no-store"))
          guard @json.parse(json)
            is Object(
              {
                "complete": done,
                "next_cursor": String(next),
                "has_more": more,
                "chunks": Array(chunks),
                ..
              },
            ) else {
            fail("invalid log page")
          }
          assert_eq(done, ToJson::to_json(completed))
          assert_eq(more, ToJson::to_json(false))
          assert_eq(chunks.length(), if completed { 0 } else { 1 })
          if !completed {
            assert_true(
              chunks[0]
              is { "step": String("check"), "text": String("live logs\n"), .. },
            )
          }
          cursor = next
        }
      },
      repo_root=root,
    )
  })
}

///|
test "run durations distinguish live elapsed time from missing historical finish times" {
  assert_eq(pipeline_duration(None, None, 5000L, false), "—")
  assert_eq(pipeline_duration(Some(1000L), None, 5000L, false), "4s")
  assert_eq(pipeline_duration(Some(1000L), None, 5000L, true), "—")
  assert_eq(pipeline_duration(Some(1000L), Some(62500L), 90000L, true), "1m 1s")
  assert_eq(pipeline_duration(Some(5000L), Some(1000L), 90000L, true), "0s")
}
