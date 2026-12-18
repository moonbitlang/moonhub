///|
async fn probe_image(
  options : Options,
  profile : @environment.Definition?,
) -> Array[String] {
  guard profile is None ||
    (
      profile is Some(environment) &&
      @environment.validate_definition(environment) is None
    ) else {
    raise InvalidConfiguration("Invalid Linux execution environment.")
  }
  let name = "moonhub-pipeline-environment-" + random_hex(16)
  defer (@async.protect_from_cancel(() => {
    ignore(docker_control(options, ["rm", "-f", name]))
    let (code, remaining) = docker_control(options, [
      "ps",
      "-aq",
      "--filter",
      "name=^" + name + "$",
    ])
    guard code == 0 && remaining.trim().is_empty() else { raise CleanupFailure }
  }) catch {
    _ => raise CleanupFailure
  })
  @async.with_timeout(60000, () => {
    let (code, output) = docker_control(options, [
      "run",
      "--rm",
      "--name",
      name,
      "--read-only",
      "--network",
      "none",
      "--user",
      "10001:10001",
      "--cap-drop",
      "ALL",
      "--security-opt",
      "no-new-privileges",
      "--pids-limit",
      "32",
      "--memory",
      "256m",
      "--cpus",
      "1",
      "--entrypoint",
      "/usr/local/bin/moonhub-runner",
      profile.map(p => p.image).unwrap_or(options.runner_image),
      "execute",
      "--probe-environment",
    ])
    guard code == 0 else {
      raise InvalidConfiguration(
        "Use a task image with multiple-environment support.",
      )
    }
    let actual : @environment.Probe = @json.from_json(@json.parse(output)) catch {
      _ =>
        raise InvalidConfiguration(
          "Runner image returned an invalid environment probe.",
        )
    }
    guard actual.environment_protocol == 1 &&
      actual.assignment_version == @protocol.assignment_version &&
      (
        profile is None ||
        (
          profile is Some(environment) &&
          environment.matches_system(actual.os_release, actual.architecture)
        )
      ) else {
      raise InvalidConfiguration(
        "Runner image does not provide the configured Linux distribution and architecture.",
      )
    }
    negotiated_capabilities(
      actual.assignment_version,
      actual.capabilities,
      containers=options.mode == LinuxCI,
    )
  })
}

///|
// The worker may run an older image or a different guest build. Advertise
// only recognized features present on both sides of the execution boundary.
fn negotiated_capabilities(
  version : Int32,
  actual : Array[String],
  containers~ : Bool,
) -> Array[String] raise ProviderError {
  guard version == @protocol.assignment_version && actual.contains("scripts") else {
    raise InvalidConfiguration(
      "runner probe has no compatible assignment protocol",
    )
  }
  @protocol.capabilities(containers~).filter(c => actual.contains(c))
}
