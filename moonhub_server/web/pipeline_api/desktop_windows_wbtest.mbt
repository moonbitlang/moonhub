///|
async test "Desktop Windows workflow and verification job route to Server 2025" {
  let fixture = @fs.read_file(
    "pipeline/workflow/fixtures/openseek-desktop-windows.yml",
  ).text()
  let definition = @workflow.parse(fixture)
  let verify_source = @fs.read_file(
    "../scripts/fixtures/windows-desktop-verify.yml",
  ).text()
  definition.jobs.push(@workflow.parse(verify_source).jobs[0])
  let sha = "62a6fba1dccf92c98d4b3c26f5dcf12a5788a8b5"
  @db_test.with_ssh_test_db(pool => {
    let context : @workflow.RunContext = {
      repository: "alice/demo",
      sha,
      event_name: "pull_request",
      head_ref: "desktop",
      base_ref: "main",
      inputs: Map([]),
      variables: Map([]),
      release_tag: None,
      event: None,
    }
    {
      ignore(
        @db_test.seed_windows_run(
          pool,
          ".github/workflows/desktop-windows.yml",
          definition.name,
          sha,
          @workflow.format_version.to_int64(),
          fixture,
          ToJson::to_json(definition).stringify(),
          ToJson::to_json(context).stringify(),
        ),
      )
      for ordinal, job in definition.jobs {
        ignore(@db_test.seed_windows_job(pool, job.id, ordinal.to_int64()))
        let id : Int64 = @db_test.job_id_for_key(pool, job.id)
        for label in job.runs_on {
          ignore(@db_test.add_job_label(pool, id, label))
        }
      }
    }
    let c = test_services(pool)
    let provider_token = @identity.random_hex(32)
    ignore(
      c.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "desktop-acceptance",
        provider_token,
        ["self-hosted", "windows", "x64", "windows-2025"],
        [{ owner: "alice", name: "demo", }],
      ),
    )
    for job in definition.jobs {
      let token = @identity.random_hex(32)
      let assignment = c.runtime
        .claim(provider_token, {
          environments: None,
          version: 1,
          runner_os: Some("windows"),
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: @identity.random_hex(16),
          attempt_token: token,
        })
        .unwrap()
      assert_eq(assignment.job.id, job.id)
      assert_eq(assignment.version, @protocol.assignment_version)
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(
        c.runtime.start(id, token, 1, execution_id=@identity.random_hex(16)),
      )
      for step in job.steps {
        for state in ["running", "success"] {
          ignore(
            c.runtime.update_step(id, token, {
              version: 1,
              step_id: step.id,
              report: if state == "running" {
                Running
              } else {
                Finished(Success)
              },
            }),
          )
        }
      }
      ignore(
        c.runtime.complete(id, token, {
          version: 1,
          conclusion: "success",
          last_log_sequence: "0",
          outputs: Map([]),
        }),
      )
    }
    assert_eq((@db_test.successful_job_count(pool) : Int64), 2L)
  })
}
