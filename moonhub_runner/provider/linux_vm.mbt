///|
async fn run_linux_vm_worker(base : Options, token : String) -> Unit {
  validate_options(base)
  guard @platform.architecture() == "x64" else {
    raise InvalidConfiguration(
      "Linux VM requires an isolated AMD64 guest with its local Docker Engine.",
    )
  }
  guard base.single_use &&
    @fs.kind("/run/moonhub-ci/profile", follow_symlink=false) is Regular &&
    @fs.read_file("/run/moonhub-ci/profile").text() == "linux-vm-v1\n" else {
    raise InvalidConfiguration(
      "Linux VM worker is missing its prepared guest profile.",
    )
  }
  let capabilities = Ref([])
  run_backend_worker(base, token, {
    os: "linux",
    capabilities,
    fresh_each_job: true,
    initialize: () => (),
    prepare: _ => {
      let (code, output) = @async.with_timeout(30000, () => {
        @process.collect_output_merged(
          "/usr/local/libexec/moonhub-ci-host",
          ["probe"],
          inherit_env=false,
          extra_env=@platform.environment(),
        )
      })
      guard code == 0 else {
        raise InvalidConfiguration("Linux VM guest probe failed.")
      }
      let actual : @environment.Probe = @json.from_json(
        @json.parse(output.text()),
      )
      guard actual.architecture == "x64" else {
        raise InvalidConfiguration("Unsupported Linux VM architecture.")
      }
      capabilities.val = negotiated_capabilities(
        actual.assignment_version,
        actual.capabilities,
        containers=true,
      )
      guard capabilities.val.contains("containers") else {
        raise InvalidConfiguration(
          "Linux VM guest lacks workflow container support.",
        )
      }
    },
    prepare_claim: _ => (),
    health: () => (),
    execute: (options, assignment, credential) => {
      // The worker owns the assignment. Only the job directory is owned by
      // the guest job account, and the attempt credential is passed over stdin.
      let root = options.workspace_root + "/" + assignment.attempt_id
      @platform.private_directory(root)
      let unit = "moonhub-linux-job-" + assignment.attempt_id + ".service"
      errdefer @async.protect_from_cancel(() => {
        let code = @async.with_timeout(15000, () => {
          @process.run(
            "/usr/bin/systemctl",
            ["stop", unit],
            inherit_env=false,
            extra_env=@platform.environment(),
          )
        })
        // systemd returns 5 when the already stopped unit has been unloaded.
        guard code == 0 || code == 5 else { raise CleanupFailure }
      })
      let manifest = root + "/assignment.json"
      @fs.write_file(
        manifest,
        ToJson::to_json(assignment).stringify(),
        create_mode=@fs.CreateNew,
        permission=0o600,
      )
      let args = [
        "execute",
        assignment.attempt_id,
        manifest,
        options.runner_server,
        options.cpus,
        options.memory,
      ]
      if options.allow_http {
        args.push("--allow-http")
      }
      let result = run_assignment_process(
        "/usr/local/libexec/moonhub-ci-host",
        args,
        @platform.environment(),
        assignment.job.timeout_minutes * 60000 + 90000,
        credential,
      )
      guard result.reported else { raise CleanupFailure }
    },
    cleanup: () => (),
  })
}
