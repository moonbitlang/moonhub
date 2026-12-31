///|
pub async fn execute(args : ArrayView[String]) -> Int32 {
  execute_matches(command().parse(argv=args))
}

///|
pub fn command() -> @argparse.Command {
  @argparse.Command(
    "runner",
    options=[
      @argparse.OptionArg(
        "local-actions",
        long="local-actions",
        requires=["unsafe-local"],
        about="Directory with node, node20 and runtime.mjs for --unsafe-local only.",
      ),
      @argparse.OptionArg(
        "server",
        long="server",
        about="MoonHub server URL, required to run an assignment.",
      ),
      @argparse.OptionArg(
        "assignment",
        long="assignment",
        about="Assignment JSON, required to run an assignment.",
      ),
      @argparse.OptionArg("workspace", long="workspace", default_values=[
        if @platform.windows() {
          "C:/workspace"
        } else {
          "/workspace"
        },
      ]),
      @argparse.OptionArg("launcher", long="launcher", default_values=[
        if @platform.windows() {
          "C:/moonhub/bin/moonhub-runner-step.exe"
        } else {
          "/usr/local/bin/moonhub-runner-step"
        },
      ]),
    ],
    flags=[
      @argparse.FlagArg(
        "probe-environment",
        long="probe-environment",
        about="Inspect the guest environment without an assignment or credentials.",
      ),
      @argparse.FlagArg(
        "allow-http",
        long="allow-http",
        about="Allow plain HTTP on a trusted development network.",
      ),
      @argparse.FlagArg(
        "unsafe-local",
        long="unsafe-local",
        about="Run trusted tests outside a container; NOT a sandbox.",
      ),
      @argparse.FlagArg(
        "linux-vm",
        long="linux-vm",
        about="Execute in a prepared single-use Linux VM.",
      ),
      @argparse.FlagArg(
        "windows-vm",
        long="windows-vm",
        about="Execute inside a prepared disposable Windows Server 2025 guest.",
      ),
      @argparse.FlagArg(
        "macos-vm",
        long="macos-vm",
        about="Execute as a local administrator in a prepared disposable macOS VM.",
      ),
    ],
    about="Execute one leased assignment. Read its 64-character attempt credential from stdin.",
  )
}

///|
pub async fn execute_matches(options : @argparse.Matches) -> Int32 {
  let paths = options.values.get("local-actions").map(p => p[0])
  if paths is Some(_) {
    guard execution_mode(options) is UnsafeLocal else {
      raise @runner.InvalidConfiguration(
        "--local-actions requires --unsafe-local",
      )
    }
  }
  let action_node = paths.map(p => p + "/node")
  let action_node20 = paths.map(p => p + "/node20")
  // Node resolves the script URL before comparing it with the CLI entry point.
  let action_runtime = match paths {
    Some(dir) => Some(@fs.realpath(dir + "/runtime.mjs"))
    None => None
  }
  let probe = @runner.environment_probe(
    action_node?,
    action_node20?,
    action_runtime?,
  )
  if options.flags.get("probe-environment").unwrap_or(false) {
    println(ToJson::to_json(probe).stringify())
    return 0
  }
  let mode = execution_mode(options)
  guard options.values.get("server") is Some(_) &&
    options.values.get("assignment") is Some(_) else {
    raise @runner.InvalidConfiguration(
      "--server and --assignment are required unless --probe-environment is set",
    )
  }
  let path = cli_value(options, "assignment")
  guard @fs.kind(path, follow_symlink=false) is Regular &&
    @fs.file_size(path) <= 2097152L else {
    raise @runner.InvalidConfiguration("invalid assignment file")
  }
  let assignment : @runner_protocol.Assignment = @json.from_json(
    @json.parse(@fs.read_file(path).text()),
  )
  guard assignment.version == @runner_protocol.assignment_version &&
    assignment.job.supported_by(probe.capabilities) else {
    raise @runner.InvalidConfiguration(
      "assignment requires unsupported runner features",
    )
  }
  let bytes : Array[Byte] = []
  @async.with_timeout(5000, () => {
    while bytes.length() <= 64 {
      let chunk = @stdio.stdin.read_some(max_len=1)
      guard chunk is Some(chunk) else { break }
      if chunk[0] == b'\r' {
        continue
      }
      if chunk[0] == b'\n' {
        break
      }
      bytes.push(chunk[0])
    }
  })
  let token = @utf8.decode(Bytes::from_array(bytes))
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM, SIGHUP, SIGBREAK])
  let report = @runner.run(
    assignment,
    token,
    {
      server: cli_value(options, "server"),
      workspace: cli_value(options, "workspace"),
      launcher: cli_value(options, "launcher"),
      allow_http: options.flags.get("allow-http").unwrap_or(false),
      mode,
      heartbeat_ms: 5000,
    },
    action_node?,
    action_node20?,
    action_runtime?,
  )
  println(ToJson::to_json(report).stringify())
  if !report.reported {
    2
  } else if report.conclusion == "success" {
    0
  } else {
    1
  }
}

///|
fn cli_value(options : @argparse.Matches, name : String) -> String {
  options.values.get(name).unwrap()[0]
}

///|
fn execution_mode(
  options : @argparse.Matches,
) -> @runner.ExecutionMode raise @runner.RunnerError {
  match
    (
      options.flags.get("unsafe-local").unwrap_or(false),
      options.flags.get("linux-vm").unwrap_or(false),
      options.flags.get("windows-vm").unwrap_or(false),
      options.flags.get("macos-vm").unwrap_or(false),
    ) {
    (false, false, false, false) if @platform.macos() => MacOSLocalVM
    (false, false, false, false) =>
      raise @runner.InvalidConfiguration("Select a VM execution mode.")
    (true, false, false, false) => UnsafeLocal
    (false, true, false, false) => LinuxVM
    (false, false, true, false) => WindowsVM
    (false, false, false, true) => MacOSVM
    _ =>
      raise @runner.InvalidConfiguration(
        "execution modes are mutually exclusive",
      )
  }
}
