///|
async test "persistent Linux VM providers route container jobs" {
  let workflow = @test_support.single_job_workflow.replace_all(
    old="    steps:",
    new="    container: debian:bookworm\n    steps:",
  )
  with_protocol_fixture(
    (coordinator, _, _, _, provider, _) => {
      assert_true(provider.labels.contains("linux"))
      let registration : @protocol.RegisterProviderRequest = {
        ..control_registration(mode="vm"),
        name: provider.name,
        provider_token: "b".repeat(64),
        schema: [
          {
            name: "execution_mode",
            title: "Execution mode",
            kind: "choice",
            required: true,
            choices: ["linux-vm"],
            minimum: 0,
            maximum: 0,
            help: "Persistent Linux VM.",
          },
        ],
        defaults: { "execution_mode": "linux-vm" },
      }
      let registered = coordinator.runtime.register_runner(
        provider_secret, registration,
      )
      assert_eq(registered.queued_jobs, 1)
      assert_eq(registered.config.get("execution_mode"), Some("linux-vm"))
      assert_eq(registered.schema.length(), 1)
      ignore(
        coordinator.runtime.sync_provider("b".repeat(64), {
          environment_protocol: Some(2),
          version: 1,
          controller_id: "persistent-vm",
          observed_revision: "1",
          applied_revision: "1",
          status: "applied",
          schema: None,
          defaults: None,
        }),
      )
      ignore(
        coordinator.runtime.register_worker("b".repeat(64), {
          version: 1,
          key: "persistent-linux",
          token: "c".repeat(64),
        }),
      )
      ignore(
        coordinator.runtime.sync_worker("c".repeat(64), {
          historical_environment_after: None,
          environment_protocol: Some(2),
          environments: Some([]),
          version: 1,
          state: "ready",
          applied_revision: "1",
        }),
      )
      let claimed = coordinator.runtime.claim(
        "c".repeat(64),
        claim_request(secret="e".repeat(64)),
      ) catch {
        @runtime.Conflict(message) => {
          println("VM claim conflict: " + message)
          None
        }
        err => raise err
      }
      assert_true(claimed is Some(_))
    },
    workflow~,
  )
}
