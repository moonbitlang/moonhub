///|
async test "a live runner keeps its job API credential and reports across Web handoffs" {
  @test_support.with_repository_test_data((pool, root) => {
    @test_support.with_runner_workspace((_, launcher, workspace) => {
      let (code, node) = @process.collect_output_merged("node", [
        "-p", "process.execPath",
      ])
      assert_eq(code, 0)
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let actor = @identity.active_user_by_name(pool, "alice")
      let workflow =
        #|name: Web handoff
        #|on: workflow_dispatch
        #|permissions: {actions: read}
        #|jobs:
        #|  check:
        #|    runs-on: self-hosted
        #|    steps:
        #|      - env:
        #|          API_TOKEN: ${{ github.token }}
        #|        run: |
        #|          api() {
        #|            printf 'header = "Authorization: Bearer %s"\n' "$API_TOKEN" |
        #|              curl --config - --fail --silent --show-error --max-time 5 --output /dev/null \
        #|                "$GITHUB_API_URL/repos/alice/demo/actions/runs/$GITHUB_RUN_ID/jobs"
        #|          }
        #|          api || exit 1
        #|          echo api-before-switch
        #|          while [ ! -f "$GITHUB_WORKSPACE/release-bridge" ]; do sleep 0.05; done
        #|          api || exit 1
        #|          echo api-on-bridge
        #|          while [ ! -f "$GITHUB_WORKSPACE/release-primary" ]; do sleep 0.05; done
        #|          api || exit 1
        #|          echo api-after-rollback
      ignore(@test_support.workflow_commit(repo.git_dir(root), workflow))
      let run = @pipeline.create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      )
      let coordinator = @runtime.Coordinator::new(pool)
      let provider = @identity.random_hex(32)
      ignore(
        coordinator.create_provider(
          @identity.active_user_by_name(pool, "admin"),
          "web-switch",
          provider,
          ["self-hosted", "linux"],
          [repo],
        ),
      )
      let lease = @identity.random_hex(32)
      guard coordinator.claim(provider, {
          version: 1,
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: @identity.random_hex(16),
          attempt_token: lease,
          runner_os: None,
          environments: None,
        })
        is Some(assignment) else {
        fail("Runner could not claim the Web handoff job")
      }
      let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
      let config = @moonback.Config(custom=[
        @moonback.Config::custom(@web_context.config_root, root),
        @moonback.Config::custom(
          @web_context.config_assets_root, @web_testkit.test_assets_root,
        ),
        @moonback.Config::custom(@web_context.config_db_pool, pool),
      ])
      let primary = @moonback.App(app_module, config~)
      defer primary.close()
      let bridge = @moonback.App(app_module, config~)
      defer bridge.close()
      let active = Ref(primary)
      let endpoint = @moonback.App(
        Module(ctx => {
          ctx.add_middleware(
            @moonback.Middleware(_ => {
              (req, res) => active.val.handle_request(req, res)
            }),
          )
        }),
      )
      defer endpoint.close()
      @async.with_task_group(group => {
        let listener = @moonback.listen(port=0)
        let serving = group.spawn(() => endpoint.serve(listener))
        defer serving.cancel()
        let running = group.spawn(() => {
          @runner.run(
            assignment,
            lease,
            {
              server: "http://127.0.0.1:\{listener.addr.port()}",
              workspace,
              launcher,
              allow_http: true,
              mode: UnsafeLocal,
              heartbeat_ms: 50,
            },
            action_node=node.text().trim().to_owned(),
            action_runtime=@fs.realpath(
              "../moonhub_runner_runtime/runner/actions/runtime.mjs",
            ),
          )
        })
        let logs = async fn() {
          coordinator.read_log_page(actor, repo, run.number, attempt).chunks
          .map(chunk => chunk.text)
          .join("")
        }
        @async.with_timeout(20000, () => {
          for
            (marker, next, gate) in [
              ("api-before-switch", bridge, "release-bridge"),
              ("api-on-bridge", primary, "release-primary"),
            ] {
            while !logs().contains(marker) {
              assert_true(
                @runtime.get_run(pool, actor, repo, run.number).state is Running,
                msg=logs(),
              )
              @async.sleep(50)
            }
            active.val = next
            @fs.write_file(workspace + "/repository/" + gate, "")
          }
          let report = running.wait()
          assert_eq(report.conclusion, "success", msg=logs())
          assert_true(report.reported)
          assert_true(logs().contains("api-after-rollback"))
        })
      })
    })
  })
}
