///|
async test "workflow containers require an eligible Linux VM provider" {
  let source = @test_support.single_job_workflow.replace_all(
    old="    steps:",
    new="    container: debian:bookworm\n    steps:",
  )
  with_protocol_fixture(
    (c, pool, _, run, _, clock) => {
      let admin = @identity.active_user_by_name(pool, "admin")
      let actor = @identity.active_user_by_name(pool, "alice")
      assert_true(run.definition.jobs[0].containers is Some(_))
      assert_true(c.runtime.claim(provider_secret, claim_request()) is None)
      let linux_vm = c.runtime.create_provider(
        admin,
        "linux-vm",
        "d".repeat(64),
        ["self-hosted", "linux", "linux-vm"],
        [protocol_repo],
      )
      let registration : @protocol.RegisterProviderRequest = {
        ..control_registration(mode="vm"),
        name: linux_vm.name,
        provider_token: "e".repeat(64),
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
      ignore(c.runtime.register_runner("d".repeat(64), registration))
      ignore(
        c.runtime.sync_provider("e".repeat(64), {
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
        c.runtime.register_worker("e".repeat(64), {
          version: 1,
          key: "persistent-linux",
          token: "f".repeat(64),
        }),
      )
      ignore(
        c.runtime.sync_worker("f".repeat(64), {
          historical_environment_after: None,
          environment_protocol: Some(2),
          environments: Some([]),
          version: 1,
          state: "ready",
          applied_revision: "1",
        }),
      )
      let restarted = @runtime.Coordinator::new(pool, clock=() => clock.val)
      assert_true(restarted.claim("f".repeat(64), claim_request()) is Some(_))
      assert_true(
        restarted
        .queue_reasons(actor, protocol_repo, run.number)
        .values()
        .all(reason => reason is @runtime.AwaitingClaim),
      )
    },
    workflow=source,
  )
}
