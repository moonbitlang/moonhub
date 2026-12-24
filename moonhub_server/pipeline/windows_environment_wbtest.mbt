///|
async test "Windows latest snapshot claims only matching 2025 providers and requires environment protocol" {
  let source =
    #|on: workflow_dispatch
    #|jobs:
    #|  check:
    #|    runs-on: windows-latest
    #|    steps: [{run: echo check}]
  with_protocol_fixture(
    (c, pool, _, run, provider, _) => {
      let admin = @identity.active_user_by_name(pool, "admin")
      let request = { ..claim_request(), runner_os: Some("windows"), }
      c.runtime.set_provider_labels(admin, provider.id, [
        "self-hosted", "windows", "x64", "windows-2022",
      ])
      assert_true(c.runtime.claim(provider_secret, request) is None)
      c.runtime.set_provider_labels(admin, provider.id, [
        "self-hosted", "windows", "x64", "windows-2025",
      ])
      let assignment = c.runtime.claim(provider_secret, request).unwrap()
      assert_eq(assignment.version, @protocol.assignment_version)
      assert_eq(assignment.job.runs_on, [
        "self-hosted", "windows", "x64", "windows-2025",
      ])
      assert_eq(run.definition.jobs[0].runs_on, assignment.job.runs_on)
      assert_true(run.workflow_source.contains("windows-latest"))
    },
    workflow=source,
  )
}

///|
async test "retired Windows runs cannot be claimed or rerun and remain readable" {
  let source = @test_support.single_job_workflow.replace_all(
    old="[self-hosted, linux]",
    new="windows-2025",
  )
  let old_source = source.replace_all(old="windows-2025", new="windows-2022")
  let definition : @workflow.Workflow = @json.from_json(
    @json.parse(
      ToJson::to_json(@workflow.parse(source))
      .stringify()
      .replace_all(old="windows-2025", new="windows-2022"),
    ),
  )
  @test_support.with_repository_test_data((pool, root) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @runtime.require_run_author(pool, actor, protocol_repo)
    let sha = @test_support.workflow_commit(
      protocol_repo.git_dir(root),
      old_source,
    )
    let c = test_services(pool).runtime
    ignore(
      c.create_provider(
        admin,
        "old-windows",
        provider_secret,
        ["self-hosted", "windows", "x64", "windows-2022"],
        [protocol_repo],
      ),
    )
    let run = pool.with_transaction(tx => {
      insert_run_snapshot(
        tx,
        Initial(Manual(Map([])), {
          repository_id: scope.id,
          repository: "alice/demo",
          actor_id: actor.id,
          pin: "refs/moonhub/pipelines/old-windows",
          workflow_path: ".github/workflows/build.yml",
          workflow_name: "Previous Windows runner",
          branch: "pipeline",
          sha,
          source: old_source,
          definition,
        }),
      )
    })
    assert_true(
      c.claim(provider_secret, {
        ..claim_request(),
        runner_os: Some("windows"),
      })
      is None,
    )
    c.cancel_run(actor, protocol_repo, run.number)
    try ignore(rerun_run(pool, root, actor, protocol_repo, run.number)) catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("use windows-2025"))
      err => raise err
    } noraise {
      _ => fail("rerun accepted a retired Windows Server 2022 environment")
    }
    let saved = @runtime.get_run(pool, actor, protocol_repo, run.number)
    assert_true(saved.definition.jobs[0].runs_on.contains("windows-2022"))
  })
}

///|
async test "Windows environment protocol retains OIDC dispatch and output contracts" {
  let source =
    #|on:
    #|  workflow_dispatch:
    #|    inputs:
    #|      enabled: {type: boolean, default: true}
    #|permissions: {contents: read, id-token: write}
    #|jobs:
    #|  check:
    #|    runs-on: windows-2025
    #|    strategy:
    #|      matrix: {mode: [native]}
    #|    outputs:
    #|      result: ${{ steps.build.outputs.result }}
    #|    steps:
    #|      - id: build
    #|        run: echo check
  with_protocol_fixture(
    (c, pool, _, _, provider, _) => {
      let admin = @identity.active_user_by_name(pool, "admin")
      c.runtime.set_provider_labels(admin, provider.id, [
        "self-hosted", "windows", "x64", "windows-2025",
      ])
      let assignment = c.runtime
        .claim(provider_secret, {
          ..claim_request(),
          runner_os: Some("windows"),
        })
        .unwrap()
      assert_eq(assignment.version, @protocol.assignment_version)
      assert_true(assignment.job.permissions.allows(IdTokenWrite))
      assert_true(assignment.job.permissions.allows(Source))
      assert_eq(
        assignment.job.dispatch_inputs.get("enabled"),
        Some(Json::boolean(true)),
      )
      assert_eq(assignment.job.context.event_name, Some("workflow_dispatch"))
      assert_eq(assignment.job.matrix.get("mode"), Some(Json::string("native")))
      assert_eq(
        assignment.job.outputs.get("result"),
        Some("${{ steps.build.outputs.result }}"),
      )
    },
    workflow=source,
  )
}
