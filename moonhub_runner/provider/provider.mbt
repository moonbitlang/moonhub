///|
async fn wait_for_docker(options : Options) -> Unit raise ProviderError {
  if @platform.windows() {
    ignore(windows_container_isolation(windows_docker_info(options)))
    return
  }
  let code = @process.run(
    options.docker,
    ["info", "--format", "{{.ServerVersion}}"],
    inherit_env=false,
    extra_env=docker_environment(options),
  ) catch {
    _ => raise TransportFailure
  }
  guard code == 0 else { raise DockerFailure(code) }
}

///|
async fn ensure_runner_image(options : Options) -> Unit raise ProviderError {
  if options.mode == LinuxCI {
    let (code, profile) = docker_control(options, [
      "image",
      "inspect",
      "--format",
      "{{index .Config.Labels \"io.moonhub.runner.execution\"}}",
      options.runner_image,
    ])
    guard code == 0 && profile.trim() == "linux-ci-v1" else {
      raise InvalidConfiguration(
        "Prepare the matching Linux CI image before arming a single-use worker.",
      )
    }
  }
  let inspected = @process.run(
    options.docker,
    ["image", "inspect", "--format", "{{.Id}}", options.runner_image],
    inherit_env=false,
    extra_env=docker_environment(options),
  ) catch {
    _ => 1
  }
  if inspected != 0 {
    let pulled = @process.run(
      options.docker,
      ["pull", options.runner_image],
      inherit_env=false,
      extra_env=docker_environment(options),
    ) catch {
      _ => 1
    }
    guard pulled == 0 else { raise DockerFailure(pulled) }
  }
  if @platform.windows() {
    verify_windows_container(options)
  }
}

///|
async fn verify_windows_container(
  options : Options,
) -> Unit raise ProviderError {
  let isolation = windows_docker_isolation(options)
  let name = "moonhub-pipeline-preflight-" + random_hex(16)
  let workspace = "moonhub-workspace-preflight-" + random_hex(16)
  defer (@async.protect_from_cancel(() => {
    ignore(docker_control(options, ["rm", "-f", name]))
    let (code, remaining) = docker_control(options, [
      "ps",
      "-aq",
      "--filter",
      "name=^" + name + "$",
    ])
    guard code == 0 && remaining.trim().is_empty() else { raise CleanupFailure }
    remove_workspace(options, workspace)
  }) catch {
    _ => raise CleanupFailure
  })
  // A running Windows daemon and a cached image do not prove that Hyper-V is
  // enabled/usable. Verify the real isolation path before advertising ready.
  @async.with_timeout(90000, () => {
    create_workspace(options, workspace, name)
    let code = @process.run(
      options.docker,
      [
        "run",
        "--rm",
        "--name",
        name,
        "--isolation",
        isolation,
        "--network",
        "none",
        "--user",
        "ContainerUser",
        "--memory",
        options.memory,
        "--cpu-count",
        options.cpus,
        "--mount",
        "type=volume,src=\{workspace},dst=C:\\workspace",
        "--entrypoint",
        "cmd.exe",
        options.runner_image,
        "/d",
        "/s",
        "/c",
        "mkdir C:\\workspace\\moonhub-preflight && echo ready>C:\\workspace\\moonhub-preflight\\ready && type C:\\workspace\\moonhub-preflight\\ready >nul && rmdir /s /q C:\\workspace\\moonhub-preflight",
      ],
      inherit_env=false,
      extra_env=docker_environment(options),
    )
    guard code == 0 else {
      raise InvalidConfiguration(
        "Windows container preflight failed; verify Docker, Hyper-V and the task image.",
      )
    }
  }) catch {
    _ =>
      raise InvalidConfiguration(
        "Windows container preflight failed; verify Docker, Hyper-V and the task image.",
      )
  }
}

///|
async fn windows_docker_info(
  options : Options,
) -> DockerPlatform raise ProviderError {
  let (code, output) = docker_control(options, [
    "info", "--format", "{{json .}}",
  ])
  guard code == 0 else { raise DockerFailure(code) }
  @json.from_json(@json.parse(output)) catch {
    _ =>
      raise InvalidConfiguration(
        "Docker returned invalid platform information.",
      )
  }
}

///|
async fn windows_docker_isolation(
  options : Options,
) -> String raise ProviderError {
  let info = windows_docker_info(options)
  let (code, image) = docker_control(options, [
    "image",
    "inspect",
    "--format",
    "{{.Os}}/{{.Architecture}}/{{.OsVersion}}",
    options.runner_image,
  ])
  guard code == 0 else { raise DockerFailure(code) }
  let image_build = windows_task_image_build(image.trim().to_owned())
  windows_container_isolation(info, image_build~)
}

///|
fn windows_task_image_build(image : String) -> Int64 raise ProviderError {
  for build in [20348L, 26100L] {
    let prefix = "windows/amd64/10.0." + build.to_string() + "."
    if image.strip_prefix(prefix) is Some(revision) &&
      @protocol.parse_decimal(revision.to_owned()) is Some(_) {
      return build
    }
  }
  raise InvalidConfiguration(
    "Runner image must target Windows Server 2022 or 2025 x64.",
  )
}

///|
fn windows_container_isolation(
  info : DockerPlatform,
  image_build~ : Int64 = 20348L,
) -> String raise ProviderError {
  guard info.os_type == "windows" &&
    ["x86_64", "amd64"].contains(info.architecture) else {
    raise InvalidConfiguration(
      "Use a Windows x64 Docker daemon, not Linux containers.",
    )
  }
  let kernel = info.kernel_version
  let build = if kernel.strip_prefix("10.0 ") is Some(rest) {
    @protocol.parse_decimal(rest.split(" ").next().unwrap_or("").to_owned())
  } else if kernel.strip_prefix("10.0.") is Some(rest) {
    @protocol.parse_decimal(rest.split(".").next().unwrap_or("").to_owned())
  } else {
    None
  }
  if (build == Some(20348L) && image_build == 20348L) ||
    (
      build == Some(26100L) &&
      [20348L, 26100L].contains(image_build) &&
      info.operating_system.to_lower().contains("server")
    ) {
    return "process"
  }
  let operating_system = info.operating_system.to_lower()
  // Moby formats client releases as "Microsoft Windows Version ..." without
  // a marketing version; older engines can retain the Windows 10 product name.
  // Build 22000+ distinguishes Windows 11 clients, while Server is excluded.
  if (
      operating_system.has_prefix("microsoft windows ") ||
      operating_system.has_prefix("windows ")
    ) &&
    !operating_system.contains("server") &&
    build is Some(build) &&
    build >= 22000L &&
    image_build == 20348L {
    return "hyperv"
  }
  raise InvalidConfiguration(
    "Use a compatible Windows Server 2022/2025 x64 host and image, or Windows 11 with a Server 2022 Hyper-V image.",
  )
}

///|
async fn cleanup_stale_containers(
  options : Options,
) -> Unit raise ProviderError {
  let (code, output) = @process.collect_output_merged(
    options.docker,
    ["ps", "-aq", "--filter", "name=^moonhub-pipeline-"],
    inherit_env=false,
    extra_env=docker_environment(options),
  ) catch {
    _ => raise DockerFailure(125)
  }
  guard code == 0 else { raise DockerFailure(code) }
  let output_text = output.text() catch {
    _ => raise InvalidConfiguration("Docker returned invalid output")
  }
  for raw_id in output_text.split("\n") {
    let id = raw_id.trim()
    if !id.is_empty() {
      guard id.iter().all(ch => ch.is_ascii_alphabetic() || ch.is_ascii_digit()) else {
        raise InvalidConfiguration("Docker returned an invalid container id")
      }
      let removed = @process.run(
        options.docker,
        ["rm", "-f", id.to_owned()],
        inherit_env=false,
        extra_env=docker_environment(options),
      ) catch {
        _ => 125
      }
      guard removed == 0 else { raise DockerFailure(removed) }
    }
  }
}

///|
fn validate_assignment(
  assignment : @protocol.Assignment,
  runner_os~ : String = if @platform.windows() { "windows" } else { "linux" },
) -> Unit raise ProviderError {
  guard [
      @protocol.version, @protocol.action_assignment_version, @protocol.toolchain_assignment_version,
      @protocol.secret_assignment_version, @protocol.remote_assignment_version, @protocol.scheduling_assignment_version,
      @protocol.dataflow_assignment_version, @protocol.dispatch_assignment_version,
      @protocol.variable_assignment_version, @protocol.oidc_assignment_version, @protocol.environment_assignment_version,
      @protocol.release_assignment_version, @protocol.profile_assignment_version,
      @protocol.compatibility_assignment_version, @protocol.run_attempt_assignment_version,
      @protocol.container_assignment_version, @protocol.source_assignment_version,
      @protocol.job_api_assignment_version, @protocol.report_assignment_version,
    ].contains(assignment.version) &&
    assignment.has_valid_numbers() &&
    assignment.state == "leased" &&
    @platform.job_os(assignment.job.runs_on) == runner_os &&
    @protocol.JobPermissions::decode(
      contents_read=assignment.job.contents_read,
      id_token_write=assignment.job.id_token_write,
      api_permissions=assignment.job.api_permissions,
    )
    is Some(_) &&
    assignment.job.api_permissions <=
    (if assignment.version >= @protocol.job_api_assignment_version {
      31
    } else {
      7
    }) &&
    (
      assignment.job.api_permissions == 0 ||
      [
        @protocol.release_assignment_version, @protocol.profile_assignment_version,
        @protocol.compatibility_assignment_version, @protocol.run_attempt_assignment_version,
        @protocol.container_assignment_version, @protocol.source_assignment_version,
        @protocol.job_api_assignment_version, @protocol.report_assignment_version,
      ].contains(assignment.version)
    ) &&
    assignment.job.timeout_minutes >= 1 &&
    assignment.job.timeout_minutes <= 360 &&
    assignment.job.steps.length() > 0 &&
    assignment.job.steps.length() <= 64 else {
    raise InvalidConfiguration("claim returned an invalid assignment")
  }
  if assignment.environment is Some(environment) {
    guard [
        @protocol.profile_assignment_version, @protocol.compatibility_assignment_version,
        @protocol.run_attempt_assignment_version, @protocol.container_assignment_version,
        @protocol.source_assignment_version, @protocol.job_api_assignment_version,
        @protocol.report_assignment_version,
      ].contains(assignment.version) &&
      runner_os == "linux" &&
      @environment.validate_definition(environment) is None else {
      raise InvalidConfiguration("claim returned an invalid pinned environment")
    }
  } else {
    guard assignment.version != @protocol.profile_assignment_version else {
      raise InvalidConfiguration("claim omitted its pinned environment")
    }
  }
}

///|
pub async fn run(
  options : Options,
  provider_token : String,
) -> Unit raise ProviderError {
  validate_options(options)
  guard provider_token.length() == 64 &&
    provider_token
    .iter()
    .all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise InvalidConfiguration(
      "provider token must be 64 lowercase hexadecimal characters",
    )
  }
  let workspace_exists = @fs.exists(options.workspace_root) catch {
    _ => raise InvalidConfiguration("cannot inspect provider workspace")
  }
  if !workspace_exists {
    @fs.mkdir(options.workspace_root, recursive=true, permission=0o700) catch {
      _ => raise InvalidConfiguration("cannot create provider workspace")
    }
  } else {
    let workspace_kind = @fs.kind(options.workspace_root, follow_symlink=false) catch {
      _ => raise InvalidConfiguration("cannot inspect provider workspace")
    }
    guard workspace_kind is Directory else {
      raise InvalidConfiguration("provider workspace is not a directory")
    }
  }
  wait_for_docker(options)
  ensure_runner_image(options)
  cleanup_stale_containers(options)
  cleanup_stale_workspaces(options)
  for ;; {
    let workspace = if @platform.windows() {
      Some(prepare_workspace(options))
    } else {
      None
    }
    let consumed = Ref(false)
    defer (@async.protect_from_cancel(() => {
      if !consumed.val && workspace is Some(prepared) {
        cleanup_workspace(options, prepared.container, prepared.volume)
      }
    }) catch {
      _ => raise CleanupFailure
    })
    let assignment = claim(options, provider_token) catch {
      Rejected(code) if code == 401 || code == 403 => raise Rejected(code)
      _ => {
        println("pipeline provider: claim temporarily unavailable")
        @async.sleep(options.poll_ms)
        continue
      }
    }
    if assignment is Some(claimed) {
      validate_assignment(claimed.assignment)
      consumed.val = true
      execute_assignment(
        options,
        claimed.assignment,
        claimed.attempt_token,
        workspace~,
      ) catch {
        CleanupFailure => raise CleanupFailure
        _ => println("pipeline provider: runner container failed")
      }
    } else {
      @async.sleep(options.poll_ms)
    }
  }
}

///|
priv struct DockerPlatform {
  os_type : String
  architecture : String
  kernel_version : String
  operating_system : String
}

///|
impl @json.FromJson for DockerPlatform with fn from_json(json, path) {
  guard json is Object(fields) else {
    raise @json.JsonDecodeError((path, "Docker info must be an object"))
  }
  {
    os_type: @json.from_json(
      fields.get("OSType").unwrap_or(Json::null()),
      path=path.add_key("OSType"),
    ),
    kernel_version: @json.from_json(
      fields.get("KernelVersion").unwrap_or(Json::null()),
      path=path.add_key("KernelVersion"),
    ),
    operating_system: fields
    .get("OperatingSystem")
    .map_or("", value => {
      @json.from_json(value, path=path.add_key("OperatingSystem"))
    }),
    architecture: @json.from_json(
      fields.get("Architecture").unwrap_or(Json::null()),
      path=path.add_key("Architecture"),
    ),
  }
}
