///|
fn container_name(attempt_id : String) -> String {
  "moonhub-pipeline-\{attempt_id}"
}

///|
fn container_args(
  options : Options,
  assignment_path : String,
  attempt_id : String,
  workspace_volume : String,
  windows_isolation~ : String = "process",
) -> Array[String] {
  let args = [
    "run",
    "--interactive",
    "--rm",
    "--name",
    container_name(attempt_id),
  ]
  if @platform.windows() {
    args.append([
      "--isolation",
      windows_isolation,
      "--user",
      "ContainerUser",
      "--memory",
      options.memory,
      "--cpu-count",
      options.cpus,
      "--mount",
      "type=volume,src=\{workspace_volume},dst=C:\\workspace",
      // Windows Docker supports directory bind mounts, not single-file binds.
      "--mount",
      "type=bind,src=" +
      assignment_path
      .strip_suffix("/assignment.json")
      .unwrap()
      .to_owned()
      .replace_all(old="/", new="\\") +
      ",dst=C:\\control,readonly",
    ])
  } else if options.mode == LinuxCI {
    // This daemon belongs to one job inside one single-use EC2. No host Docker
    // socket or bootstrap files enter the task container.
    args.append([
      "--privileged",
      "--cgroupns",
      "private",
      "--pids-limit",
      "512",
      "--memory",
      options.memory,
      "--cpus",
      options.cpus,
      "--tmpfs",
      "/tmp:rw,exec,nosuid,nodev,size=1g",
      "--mount",
      "type=volume,src=\{workspace_volume},dst=/workspace",
      "--mount",
      "type=volume,src=\{workspace_volume}-docker,dst=/var/lib/docker",
      "--mount",
      "type=bind,src=\{assignment_path},dst=/control/assignment.json,readonly",
    ])
  } else {
    args.append([
      "--read-only",
      "--cap-drop",
      "ALL",
      "--security-opt",
      "no-new-privileges",
      "--pids-limit",
      options.pids_limit.to_string(),
      "--memory",
      options.memory,
      "--cpus",
      options.cpus,
      "--tmpfs",
      "/tmp:rw,exec,nosuid,nodev,size=1g",
      "--mount",
      "type=volume,src=\{workspace_volume},dst=/workspace",
      "--mount",
      "type=bind,src=\{assignment_path},dst=/control/assignment.json,readonly",
    ])
  }
  if !options.network.is_empty() {
    args.push("--network")
    args.push(options.network)
  }
  if !options.runner_host.is_empty() {
    args.push("--add-host")
    args.push(options.runner_host + ":" + options.runner_host_ip)
  }
  args.push(options.runner_image)
  args.push("--server")
  args.push(options.runner_server)
  args.push("--assignment")
  args.push(
    if @platform.windows() {
      "C:/control/assignment.json"
    } else {
      "/control/assignment.json"
    },
  )
  if options.mode == LinuxCI {
    args.push("--linux-ci")
  }
  if options.allow_http {
    args.push("--allow-http")
  }
  args
}

///|
async fn run_container(
  options : Options,
  assignment : @protocol.Assignment,
  attempt_token : String,
  assignment_path : String,
  workspace_volume : String,
) -> AssignmentResult {
  let args = container_args(
    options,
    assignment_path,
    assignment.attempt_id,
    workspace_volume,
    windows_isolation=if @platform.windows() {
      windows_docker_isolation(options)
    } else {
      "process"
    },
  )
  run_assignment_process(
    options.docker,
    args,
    docker_environment(options),
    assignment.job.timeout_minutes * 60000 + 90000,
    attempt_token,
    docker_diagnostics=true,
  )
}

///|
async fn execute_assignment(
  options : Options,
  assignment : @protocol.Assignment,
  attempt_token : String,
  workspace~ : PreparedWorkspace? = None,
) -> Unit {
  let attempt_id = assignment.attempt_id
  let workspace_volume = if workspace is Some(workspace) {
    workspace.volume
  } else {
    "moonhub-workspace-\{attempt_id}-\{random_hex(16)}"
  }
  let root = options.workspace_root + "/" + attempt_id
  // A Windows workspace is prepared before claiming. Cleanup owns it as soon
  // as the claim is consumed, even if the assignment directory cannot be made.
  defer @async.protect_from_cancel(() => {
    // Release the container bind mount first. A volume cleanup failure
    // must still remove the private assignment and stop further claims.
    defer (@fs.rmdir(root, recursive=true) catch { _ => () })
    cleanup_workspace(options, container_name(attempt_id), workspace_volume)
    if options.mode == LinuxCI {
      remove_workspace(options, workspace_volume + "-docker")
    }
  })
  @platform.private_directory(root, readable=@platform.windows()) catch {
    _ => raise DockerFailure(125)
  }
  if workspace is None {
    guard !@platform.windows() else {
      raise InvalidConfiguration(
        "Windows workspace must be prepared before claiming",
      )
    }
    create_workspace(options, workspace_volume, container_name(attempt_id))
    if options.mode == LinuxCI {
      create_workspace(
        options,
        workspace_volume + "-docker",
        container_name(attempt_id),
      )
    }
  }
  let assignment_path = root + "/assignment.json"
  @fs.write_file(
    assignment_path,
    ToJson::to_json(assignment).stringify(),
    create_mode=@fs.CreateNew,
    permission=0o600,
  )
  // Host workers run as root while task containers use an unprivileged UID.
  // Docker bind mounts retain the host file mode. Keep the parent private,
  // but make this credential-free manifest readable through its read-only mount.
  // Set the mode explicitly because the host service may have a restrictive umask.
  if !@platform.windows() {
    @fs.chmod(assignment_path, 0o444)
  }
  let result = run_container(
    options, assignment, attempt_token, assignment_path, workspace_volume,
  ) catch {
    Stopped => raise Stopped
    _ => raise DockerFailure(125)
  }
  guard result.reported else { raise DockerFailure(result.code) }
}
