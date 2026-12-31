///|
priv struct ValidatedAssignment {
  assignment : @protocol.Assignment
  options : Options
  lease_deadline : Int64
}

///|
async fn validate_assignment(
  assignment : @protocol.Assignment,
  options : Options,
) -> ValidatedAssignment {
  let start = monotonic_ms()
  // Detach every mutable collection, including nested JSON, before the
  // first suspension so callers cannot swap steps or grants after validation.
  let assignment : @protocol.Assignment = @json.from_json(
    @json.parse(ToJson::to_json(assignment).stringify()),
  ) catch {
    _ => raise InvalidConfiguration("invalid assignment")
  }
  guard assignment.version == @protocol.assignment_version &&
    assignment.state == "leased" &&
    (
      @platform.job_os(assignment.job.runs_on) == @platform.os() ||
      options.mode == UnsafeLocal
    ) &&
    assignment.has_valid_numbers() &&
    assignment.job.steps.length() > 0 &&
    assignment.job.steps.length() <= 64 else {
    raise InvalidConfiguration("runner requires a fresh leased assignment")
  }
  guard assignment.job.supported_by(
    @protocol.capabilities(containers=options.mode == LinuxVM),
  ) else {
    raise InvalidConfiguration(
      "invalid permissions or unavailable assignment capabilities",
    )
  }
  guard assignment.job.timeout_minutes >= 1 &&
    assignment.job.timeout_minutes <= 360 &&
    options.heartbeat_ms >= 50 &&
    options.heartbeat_ms <= 10000 else {
    raise InvalidConfiguration("invalid job timeout or heartbeat interval")
  }
  if assignment.job.context.container_plan is Some(plan) {
    guard options.mode == LinuxVM && @platform.os() == "linux" else {
      raise InvalidConfiguration("Workflow containers require a Linux VM.")
    }
    let encoded = ToJson::to_json(plan).stringify()
    guard @utf8.encode(encoded).length() <= 65536 else {
      raise InvalidConfiguration("container plan exceeds 64 KiB")
    }
  }
  guard options.mode != LinuxVM || @platform.os() == "linux" else {
    raise InvalidConfiguration("Linux CI requires Linux.")
  }
  guard (
      !assignment.job.runs_on.contains("windows-vm") ||
      options.mode == WindowsVM
    ) &&
    (
      options.mode != WindowsVM ||
      (
        @platform.windows() &&
        @platform.windows_build() == 26100 &&
        @platform.architecture() == "x64"
      )
    ) else {
    raise InvalidConfiguration(
      "Windows VM mode requires a prepared Server 2025 x64 guest.",
    )
  }
  guard (
      !assignment.job.runs_on.contains("macos-vm") || options.mode == MacOSVM
    ) &&
    (
      options.mode != MacOSVM ||
      (
        @platform.macos() &&
        @platform.architecture() == "arm64" &&
        !assignment.job.runs_on.contains("x64") &&
        !assignment.job.runs_on.contains("macos-14")
      )
    ) else {
    raise InvalidConfiguration(
      "macOS VM mode requires a prepared macOS 15 ARM64 guest.",
    )
  }
  guard monotonic_ms() >= 0L && prepare_agent(options.mode.native_code()) == 0 else {
    raise InvalidConfiguration(
      if options.mode == WindowsVM {
        "Windows VM executor requires an isolated guest and an elevated local job account."
      } else if options.mode == MacOSVM {
        "macOS VM executor requires a virtualized macOS guest and its dedicated administrator account."
      } else if options.mode == LinuxVM {
        "Linux VM execution requires a prepared single-use guest."
      } else {
        "Local macOS VM execution requires the dedicated non-administrator guest account."
      },
    )
  }
  check_runner_environment(assignment.job.runs_on)
  if assignment.environment is Some(environment) {
    check_pinned_environment(environment)
  }
  let workspace = @fs.realpath(options.workspace)
  guard @fs.kind(workspace) is Directory && @fs.readdir(workspace).is_empty() else {
    raise InvalidConfiguration("workspace must be an empty directory")
  }
  let launcher = @fs.realpath(options.launcher)
  guard @fs.kind(launcher) is Regular && @fs.can_execute(launcher) else {
    raise InvalidConfiguration("step launcher is not executable")
  }
  guard assignment.job.outputs.length() <= 100 &&
    assignment.job.needs.length() <= 16 &&
    @utf8.encode(ToJson::to_json(assignment.job.outputs).stringify()).length() <=
    65536 &&
    @utf8.encode(ToJson::to_json(assignment.job.needs).stringify()).length() <=
    270336 else {
    raise InvalidConfiguration("job dataflow exceeds limits")
  }
  guard assignment.job.dispatch_inputs.length() <= 25 &&
    assignment.job.dispatch_inputs
    .values()
    .all(value => {
      match value {
        String(text) => !text.contains("\u{0000}")
        True | False => true
        Number(value, ..) => !value.is_nan() && !value.is_inf()
        _ => false
      }
    }) &&
    @utf8.encode(ToJson::to_json(assignment.job.dispatch_inputs).stringify()).length() <=
    65535 &&
    @utf8.encode(ToJson::to_json(assignment.job.event).stringify()).length() <=
    196608 else {
    raise InvalidConfiguration("dispatch context exceeds limits")
  }
  guard assignment.job.variables.length() <= 500 &&
    @utf8.encode(ToJson::to_json(assignment.job.variables).stringify()).length() <=
    262144 &&
    assignment.job.variables
    .iter()
    .all(entry => {
      let name = entry.0
      !name.is_empty() &&
      name.length() <= 100 &&
      name.get_char(0) is Some(first) &&
      (first.is_ascii_alphabetic() || first == '_') &&
      name
      .iter()
      .all(ch => ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '_') &&
      name == name.to_upper() &&
      !["__PROTO__", "PROTOTYPE", "CONSTRUCTOR"].contains(name) &&
      !["GITHUB_", "MOONHUB_", "RUNNER_"].any(prefix => name.has_prefix(prefix)) &&
      !entry.1.contains("\u{0000}") &&
      @utf8.encode(entry.1).length() <= 49152
    }) else {
    raise InvalidConfiguration("invalid or oversized repository variables")
  }
  let ids : Map[String, Bool] = Map([])
  let mut checkouts = 0
  for step in assignment.job.steps {
    let bindings = step.kind.secret_bindings(step.settings)
    guard !step.id.is_empty() &&
      !ids.contains(step.id) &&
      step.timeout_minutes >= 0 &&
      step.timeout_minutes <= 360 else {
      raise InvalidConfiguration("invalid step plan")
    }
    match step.kind {
      Run(script) => {
        guard ["", "sh", "bash", "pwsh", "cmd"].contains(script.shell) &&
          !script.run.trim().is_empty() &&
          !script.run.contains("\u{0000}") &&
          @utf8.encode(script.run).length() <= 65536 else {
          raise InvalidConfiguration("invalid script")
        }
      }
      Action(action) => {
        guard action.inputs.length() <= 100 else {
          raise InvalidConfiguration("too many action inputs")
        }
        let seen : Map[String, Bool] = Map([])
        for name, input in action.inputs {
          let key = @actions.input_env(name)
          let text = match input {
            Literal(s) | Template(s) | Secret(s) => s
          }
          guard @actions.valid_input_name(name) &&
            !seen.contains(key) &&
            !step.settings.bindings.contains(key) &&
            !text.contains("\u{0000}") &&
            @utf8.encode(text).length() <= 65536 else {
            raise InvalidConfiguration("invalid action input")
          }
          seen[key] = true
        }
      }
      Checkout | SetupMoonBit(_) => {
        if step.kind is Checkout {
          checkouts += 1
        }
        guard checkouts <= 1 &&
          step.settings.bindings.is_empty() &&
          step.settings.condition is None &&
          step.settings.continue_on_error is None else {
          raise InvalidConfiguration("invalid built-in action")
        }
      }
    }
    for policy in [step.settings.condition, step.settings.continue_on_error] {
      if policy is Some(value) {
        guard !value.contains("\u{0000}") &&
          @utf8.encode(value).length() <= 65536 else {
          raise InvalidConfiguration("invalid step expression")
        }
      }
    }
    ids[step.id] = true
    guard step.settings.overrides().length() <= 100 &&
      step.settings.bindings.length() <= 300 &&
      step.settings.literals().length() + bindings.length() <= 300 else {
      raise InvalidConfiguration("too many step environment variables")
    }
    for name, secret in bindings {
      guard (
          valid_secret_env_name(name) ||
          (
            step.kind is Action(_) &&
            name.strip_prefix("INPUT_") is Some(input) &&
            @actions.valid_input_name(input.to_owned())
          )
        ) &&
        !secret.is_empty() &&
        secret.length() <= 100 &&
        secret.get_char(0) is Some(first) &&
        (first.is_ascii_alphabetic() || first == '_') &&
        secret
        .iter()
        .all(ch => ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '_') &&
        secret == secret.to_upper() &&
        !["GITHUB_", "MOONHUB_", "RUNNER_"].any(prefix => {
          secret.has_prefix(prefix)
        }) else {
        raise InvalidConfiguration("invalid secret environment reference")
      }
    }
    for name, binding in step.settings.bindings {
      guard valid_secret_env_name(name) else {
        raise InvalidConfiguration(
          "step contains a reserved or unsafe environment variable",
        )
      }
      match binding.value() {
        Literal(value) | Template(value) => {
          guard !value.contains("\u{0000}") &&
            @utf8.encode(value).length() <= 65536 else {
            raise InvalidConfiguration("invalid step environment value")
          }
        }
        Secret(_) => ()
      }
    }
  }
  let remaining = parse_runner_int64(assignment.lease_until_ms) -
    parse_runner_int64(assignment.server_time_ms)
  {
    assignment,
    options: { ..options, workspace, launcher, },
    lease_deadline: start + remaining,
  }
}

///|
async fn step_directory(workspace : String, relative : String) -> String {
  guard relative.length() <= 512 && @platform.valid_relative(relative) else {
    raise InvalidConfiguration("working directory escapes workspace")
  }
  let cwd = @fs.realpath(workspace + "/" + relative)
  guard @platform.within(workspace, cwd) && @fs.kind(cwd) is Directory else {
    raise InvalidConfiguration("working directory escapes workspace")
  }
  cwd
}

///|
async fn Runtime::step_state(
  self : Runtime,
  index : Int32,
  report : @protocol.StepUpdate,
) -> Unit {
  let step = self.assignment.job.steps[index]
  self.steps[index] = { step_id: step.id, progress: Reported(report), }
  let request : @protocol.StepRequest = {
    version: @protocol.version,
    step_id: step.id,
    report,
  }
  ignore(self.request("steps", ToJson::to_json(request)))
}

///|
async fn Runtime::execute_script(
  self : Runtime,
  step_id : String,
  step_env : Map[String, String],
  script : String,
  timeout_ms : Int32,
  shell~ : String = if @platform.windows() { "pwsh" } else { "bash" },
  directory~ : String = ".",
  inherit_moon~ : Bool = true,
  secrets~ : Map[String, String] = Map([]),
) -> Int32 {
  let cwd = step_directory(self.options.workspace, directory)
  let env = @platform.environment()
  let job_env : Map[String, String] = {
    "PATH": "/opt/moon/bin:/usr/local/bin:/usr/bin:/bin",
    "HOME": self.job_home,
    "TMPDIR": self.action_temp,
    "MOON_HOME": self.job_home + "/.moon",
    "LANG": "C.UTF-8",
    "CI": "true",
    "RUNNER_OS": if @platform.windows() {
      "Windows"
    } else if @platform.macos() {
      "macOS"
    } else {
      "Linux"
    },
    "RUNNER_TEMP": self.action_temp,
  }
  if @platform.macos() || self.options.mode == LinuxVM {
    job_env["PATH"] = "/opt/moon/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  }
  if @platform.windows() {
    job_env["PATH"] = env
      .get("PATH")
      .unwrap_or("C:/Windows/System32;C:/Windows")
    job_env["PROCESSOR_ARCHITECTURE"] = "AMD64"
    job_env["USERPROFILE"] = self.job_home
    job_env["APPDATA"] = self.job_home + "/AppData/Roaming"
    job_env["LOCALAPPDATA"] = self.job_home + "/AppData/Local"
    job_env["TEMP"] = self.action_temp
    job_env["TMP"] = self.action_temp
  }
  for key, value in job_env {
    env[if @platform.windows() { key.to_upper() } else { key }] = value
  }
  for key, value in step_env {
    env[if @platform.windows() { key.to_upper() } else { key }] = value
  }
  for key, value in secrets {
    env[if @platform.windows() { key.to_upper() } else { key }] = value
  }
  if !self.moon_home.is_empty() && inherit_moon {
    env["MOON_HOME"] = self.moon_home
    env["PATH"] = self.moon_home +
      (if @platform.windows() { "/bin;" } else { "/bin:" }) +
      env.get("PATH").unwrap_or("/usr/local/bin:/usr/bin:/bin")
  }
  env["GITHUB_WORKSPACE"] = self.options.workspace
  env["GITHUB_SHA"] = self.assignment.commit_sha
  env["GITHUB_REPOSITORY"] = self.assignment.repository
  if self.assignment.job.context.run_number is Some(value) {
    env["GITHUB_RUN_NUMBER"] = value
  }
  let script = if @platform.windows() && (shell.is_empty() || shell == "pwsh") {
    let filename = script + ".ps1"
    @fs.write_file(
      filename,
      "$ErrorActionPreference = 'Stop'\n$ProgressPreference = 'SilentlyContinue'\n" +
      @fs.read_file(script).text() +
      "\nif (Test-Path variable:LASTEXITCODE) { exit $LASTEXITCODE }\n",
      permission=0o600,
    )
    filename
  } else if @platform.windows() && shell == "cmd" {
    let filename = script + ".cmd"
    let normalized = @fs.read_file(script)
      .text()
      .replace_all(old="\r\n", new="\n")
      .replace_all(old="\n", new="\r\n")
    @fs.write_file(
      filename,
      "@echo off\r\n" + normalized + "\r\nexit /b %errorlevel%\r\n",
      permission=0o600,
    )
    filename
  } else {
    script
  }
  @async.with_timeout(
    timeout_ms,
    () => {
      // Keep pipe handles alive until every reader has left the task group.
      // Closing a Windows handle during task unwinding removes it from IOCP
      // before a pending reader receives its completion notification.
      let (out, out_writer) = @process.read_from_process()
      defer out.close()
      let (err, err_writer) = @process.read_from_process()
      defer err.close()
      let (input, gate) = if @platform.windows() {
        let (reader, writer) = @process.write_to_process()
        (reader, Some(writer))
      } else {
        (@process.redirect_from_file("/dev/null"), None)
      }
      defer (if gate is Some(writer) { writer.close() })
      let retained = Ref(0L)
      defer release_step(retained.val)
      @async.with_task_group(group => {
        // EOF also releases a launcher if spawn/retention fails before startup.
        errdefer (if gate is Some(writer) { writer.close() })
        let process = @process.spawn(
          group,
          self.options.launcher,
          if @platform.windows() {
            [shell, script, "--wait-for-agent"]
          } else if self.options.mode == LinuxVM {
            [shell, script, "--linux-vm"]
          } else {
            [shell, script]
          },
          inherit_env=false,
          extra_env=env,
          stdin=input,
          stdout=out_writer,
          stderr=err_writer,
          cwd~,
          cancel_handler=@process.CancellationHandler(pid => {
            if @platform.windows() {
              if retained.val == 0L {
                retained.val = retain_step(pid)
              }
              stop_step(retained.val)
              if gate is Some(writer) {
                writer.close()
              }
            } else {
              kill_group(pid)
            }
          }),
        )
        // The body is unwound before the task group joins its children. Stop
        // the Windows tree here, so cancelled pipe/wait tasks can finish even
        // when cancellation came from a deadline, log limit or host signal.
        errdefer (if @platform.windows() { stop_step(retained.val) })
        if @platform.windows() {
          if retained.val == 0L {
            retained.val = retain_step(process.pid)
          }
          guard retained.val != 0L else {
            raise InvalidConfiguration("cannot retain step cancellation handle")
          }
          if gate is Some(writer) {
            writer.write(b"\x01")
            writer.close()
          }
        } else {
          self.groups.push(process.pid)
        }
        let drain_until = Ref(0L)
        let stdout = group.spawn(() => {
          if @platform.windows() {
            @async.protect_from_cancel(() => {
              self.stream_log(out, step_id, "stdout", drain_until)
            })
          } else {
            self.stream_log(out, step_id, "stdout", drain_until)
          }
        })
        let stderr = group.spawn(() => {
          if @platform.windows() {
            @async.protect_from_cancel(() => {
              self.stream_log(err, step_id, "stderr", drain_until)
            })
          } else {
            self.stream_log(err, step_id, "stderr", drain_until)
          }
        })
        let code = process.wait()
        // Keep the real exit even if draining logs or publishing reports fails.
        if code != 0 {
          self.record(self.phase, ProcessExit, exit_code=code)
        }
        drain_until.val = monotonic_ms() + 250L
        stdout.wait()
        stderr.wait()
        code
      })
    },
    error=Stopped("timed_out"),
  )
}

///|
async fn Runtime::execute_steps(
  self : Runtime,
  scratch : String,
  source : (async () -> Bytes)?,
  moonbit_installer : async () -> Bytes,
) -> String {
  let backend = self.assignment.job.script_backend()
  let mut failed = false
  for index, step in self.assignment.job.steps {
    self.check_live()
    self.current_step = step.id
    self.phase_started = monotonic_ms()
    self.phase = match step.kind {
      Run(_) => "script"
      Action(_) => "action"
      Checkout => "checkout"
      SetupMoonBit(_) => "setup"
    }
    self.shell = match step.kind {
      Run(script) =>
        Some(
          if !script.shell.is_empty() {
            script.shell
          } else if @platform.windows() {
            "pwsh"
          } else {
            "bash"
          },
        )
      Action(_) => Some("node")
      _ => None
    }
    self.step_state(index, Running)
    self.check_live()
    let script = "\{scratch}/step-\{index}.sh"
    if failed && backend == Node && step.kind is (Checkout | SetupMoonBit(_)) {
      self.step_state(index, Finished(Skipped))
      continue
    }
    let mut skipped = false
    let initial_events = self.events.length()
    let code = try {
      let remaining = self.deadline - monotonic_ms()
      guard remaining > 0L else { raise Stopped("timed_out") }
      let timeout = if step.timeout_minutes > 0 {
        Int64::min(remaining, step.timeout_minutes.to_int64() * 60000L)
      } else {
        remaining
      }
      if step.kind is SetupMoonBit(_) {
        @async.with_timeout(
          Int64::min(timeout, 2147483647L).to_int(),
          () => {
            self.setup_moonbit(
              step,
              index,
              scratch,
              moonbit_installer,
              Int64::min(timeout, 2147483647L).to_int(),
            )
          },
          error=Stopped("timed_out"),
        )
      } else if step.kind is Checkout {
        guard self.assignment.job.permissions.allows(Source) else {
          raise InvalidConfiguration("job permissions deny contents access")
        }
        @async.with_timeout(
          Int64::min(timeout, 30000L).to_int(),
          () => self.checkout(scratch, source),
          error=Stopped("timed_out"),
        )
        self.upload(
          step.id,
          "stdout",
          "Checked out pinned source " + self.assignment.commit_sha + "\n",
        )
        0
      } else {
        let fetching_started = monotonic_ms()
        let bindings = step.kind.secret_bindings(step.settings)
        let secrets = if bindings.is_empty() {
          Map([])
        } else {
          self.phase = "secrets"
          let response = @async.with_timeout(
            Int64::min(timeout, 2147483647L).to_int(),
            () => {
              (self.secrets)({
                version: @protocol.version,
                execution_id: self.execution_id,
                step_id: step.id,
              })
            },
            error=Stopped("timed_out"),
          ) catch {
            Rejected(code) if [400, 403, 404, 409].contains(code) => {
              self.communication_error("secrets", Rejected(code))
              self.upload(
                step.id,
                "stderr",
                "runner: repository secret access denied\n",
              )
              raise InvalidConfiguration("repository secret access denied")
            }
            err => raise err
          }
          guard response.version == @protocol.version &&
            response.env.length() == bindings.length() &&
            response.env
            .iter()
            .all(entry => {
              bindings.contains(entry.0) &&
              !entry.1.contains("\u{0000}") &&
              @utf8.encode(entry.1).length() <= 16384
            }) else {
            raise InvalidResponse
          }
          self.check_live()
          self.phase = if step.kind is Run(_) { "script" } else { "action" }
          response.env
        }
        let script_timeout = timeout - (monotonic_ms() - fetching_started)
        guard script_timeout > 0L else { raise Stopped("timed_out") }
        if backend == Node {
          let (code, was_skipped) = self.execute_action_step(
            step,
            index,
            scratch,
            Int64::min(script_timeout, 2147483647L).to_int(),
            secrets,
            failed,
          )
          skipped = was_skipped
          code
        } else {
          guard step.kind is Run(script_step) else {
            raise InvalidConfiguration("missing script")
          }
          @fs.write_file(
            script,
            script_step.run,
            create_mode=CreateNew,
            permission=0o600,
          )
          self.execute_script(
            step.id,
            step.settings.literals(),
            shell=script_step.shell,
            directory=script_step.working_directory,
            script,
            Int64::min(script_timeout, 2147483647L).to_int(),
            secrets~,
          )
        }
      }
    } catch {
      Stopped(reason) => raise Stopped(reason)
      err if @async.is_being_cancelled() => raise err
      err if err is (TransportFailure | Rejected(_) | InvalidResponse) => {
        if self.events.length() == initial_events {
          self.communication_error(self.phase, err)
        }
        raise Stopped("lost")
      }
      err => {
        if err is @async.TimeoutError && step.kind is Checkout {
          self.record("checkout", CheckoutTimeout, limit_ms=30000)
        } else {
          self.record(self.phase, Internal)
        }
        self.upload(
          step.id,
          "stderr",
          if step.kind is SetupMoonBit(_) {
            "runner: MoonBit setup failed\n"
          } else if step.kind is Action(_) {
            "runner: GitHub action execution failed\n"
          } else if step.kind is Run(_) {
            "runner: could not prepare or start step\n"
          } else {
            "runner: source checkout failed\n"
          },
        )
        1
      }
    }
    let outcome : @protocol.StepOutcome = if code == 0 && skipped {
      Skipped
    } else if code == 0 {
      Success
    } else {
      Failure(@protocol.StepExitCode::new(code))
    }
    self.step_state(index, Finished(outcome))
    if code != 0 {
      failed = true
      if backend == Native {
        return "failure"
      }
    }
  }
  self.current_step = ""
  self.shell = None
  if backend == Node {
    self.phase = "post"
    self.phase_started = monotonic_ms()
    let code = self.execute_action_posts(scratch, failed)
    if code != 0 {
      failed = true
    }
  }
  if failed {
    "failure"
  } else {
    "success"
  }
}

///|
async fn Runtime::checkout(
  self : Runtime,
  scratch : String,
  source : (async () -> Bytes)?,
) -> Unit {
  guard source is Some(fetch) else {
    raise InvalidConfiguration("source unavailable")
  }
  let archive = @async.with_timeout(30000, fetch)
  self.check_live()
  let archive_path = scratch + "/source.tar"
  @fs.write_file(archive_path, archive, create_mode=CreateNew, permission=0o600)
  self.extract_source(archive_path)
}

///|
async fn Runtime::monitor(self : Runtime) -> String {
  let mut next = monotonic_ms() + self.options.heartbeat_ms.to_int64()
  for ;; {
    self.check_live() catch {
      Stopped(reason) => {
        self.stopped = reason
        return reason
      }
      err => raise err
    }
    if monotonic_ms() >= next {
      let request : @protocol.VersionRequest = { version: @protocol.version, }
      // The independent timeout below prevents a stalled heartbeat from extending execution.
      let remaining = Int64::min(self.lease_until, self.deadline) -
        monotonic_ms()
      let status = @async.with_timeout(Int64::max(1L, remaining).to_int(), () => {
        self.request("heartbeat", ToJson::to_json(request))
      }) catch {
        err => {
          if err is @async.TimeoutError {
            self.communication_error("heartbeat", err)
          }
          self.stopped = if monotonic_ms() >= self.deadline {
            "timed_out"
          } else {
            "lost"
          }
          return self.stopped
        }
      }
      if status.state != "running" {
        self.record("heartbeat", MalformedResponse)
        self.stopped = "lost"
      } else {
        self.heartbeat = Some(monotonic_ms())
      }
      next = monotonic_ms() + self.options.heartbeat_ms.to_int64()
    }
    @async.sleep(50)
  }
}

///|
async fn Runtime::cleanup_processes(self : Runtime, outcome : String) -> Unit {
  for pid in self.groups {
    kill_group(pid)
  }
  let containers_clean = try {
    let code = self.cleanup_containers()
    if code != 0 {
      self.record("containers", CleanupFailed, exit_code=code, outcome~)
    }
    code == 0
  } catch {
    err => {
      if err is @async.TimeoutError {
        self.record("containers", CleanupFailed, outcome~, limit_ms=15000)
      } else {
        self.record("containers", CleanupFailed, outcome~)
      }
      false
    }
  }
  if self.options.mode != UnsafeLocal {
    kill_namespace()
    // Privileged job descendants can change UID. The ASG controller retires
    // the entire guest after the job reaches a terminal state.
    if self.options.mode == LinuxVM {
      guard containers_clean else { raise Stopped("lost") }
      return
    }
    for _ in 0..<100 {
      if reap_namespace() == 0 {
        return
      }
      @async.sleep(10)
    }
    self.record("processes", CleanupFailed, outcome~, limit_ms=1000)
    raise Stopped("lost")
  }
}

///|
async fn Runtime::extract_source(self : Runtime, archive : String) -> Unit {
  let workspace = self.options.workspace
  // Earlier steps may run before explicit checkout. Require a clean workspace
  // before extracting either a server snapshot or an archive from the bundle.
  guard @fs.readdir(workspace).all(name => [".home", ".tmp"].contains(name)) else {
    raise InvalidConfiguration("checkout requires an empty source workspace")
  }
  let code = @process.run(
    if @platform.windows() {
      "C:/Windows/System32/tar.exe"
    } else {
      "tar"
    },
    ["-xkf", archive, "-C", workspace, "--no-same-owner"],
    inherit_env=false,
    extra_env=@platform.environment(),
  ) catch {
    _ => {
      self.record("checkout", Internal)
      raise Stopped("failure")
    }
  }
  guard code == 0 else {
    self.record("checkout", ProcessExit, exit_code=code)
    raise Stopped("failure")
  }
}

///|
async fn execute_assignment(
  validated : ValidatedAssignment,
  post : async (String, Json, Int64) -> (@protocol.LeaseState, Int64),
  send_event? : async (@protocol.DiagnosticRequest) -> Unit,
  attempts~ : Map[String, (Int32, Int32?)] = Map([]),
  source? : async () -> Bytes,
  implicit_source? : async (String) -> Unit,
  source_runtime? : async (@protocol.ExecutionRequest) -> @protocol.ApiRuntime,
  action_node~ : String = default_action_node(),
  action_node20~ : String = default_action_node20(),
  action_runtime~ : String = default_action_runtime(),
  moonbit_installer~ : async () -> Bytes = fetch_moonbit_installer,
  dependencies? : async (@protocol.ExecutionRequest) -> @protocol.ApiRuntime,
  api? : async (@protocol.ExecutionRequest) -> @protocol.ApiRuntime,
  oidc? : async (@protocol.ExecutionRequest) -> @protocol.OidcRuntime,
  artifacts? : async (@protocol.ArtifactRuntimeRequest) -> @protocol.ArtifactRuntime,
  secrets~ : async (@protocol.SecretRequest) -> @protocol.SecretResponse = _ => {
    raise InvalidConfiguration("secret service unavailable")
  },
) -> Report {
  let { assignment, options, lease_deadline, } = validated
  guard monotonic_ms() < lease_deadline &&
    @fs.realpath(options.workspace) == options.workspace &&
    @fs.kind(options.workspace, follow_symlink=false) is Directory &&
    @fs.readdir(options.workspace).is_empty() &&
    @fs.realpath(options.launcher) == options.launcher &&
    @fs.kind(options.launcher, follow_symlink=false) is Regular &&
    @fs.can_execute(options.launcher) else {
    raise InvalidConfiguration("expired lease or changed runner paths")
  }
  let scratch = @fs.tmpdir(prefix="moonhub-runner-")
  errdefer (@async.protect_from_cancel(() => @fs.rmdir(scratch, recursive=true)) catch {
    _ => ()
  })
  let root = options.workspace
  let backend = assignment.job.script_backend()
  let options = if backend == Node {
    @fs.mkdir(root + "/repository", permission=0o700)
    { ..options, workspace: root + "/repository", }
  } else {
    options
  }
  let runtime : Runtime = {
    events: [],
    sent: 0,
    budget: 1000L,
    send_event,
    attempts,
    started: monotonic_ms(),
    phase_started: monotonic_ms(),
    phase: "start",
    current_step: "",
    shell: None,
    heartbeat: None,
    post,
    execution_id: execution_nonce(),
    assignment,
    options,
    lock: @async.Mutex(),
    steps: assignment.job.steps.map(step => {
      step_id: step.id,
      progress: Pending,
    }),
    groups: [],
    sequence: 0L,
    bytes: 0L,
    lease_until: lease_deadline.min(monotonic_ms() + 15000L),
    deadline: monotonic_ms() +
    assignment.job.timeout_minutes.to_int64() * 60000L,
    stopped: "",
    job_outputs: Map([]),
    reporting_until: 0L,
    moon_home: "",
    secrets,
    artifacts,
    oidc,
    api,
    dependencies,
    source_runtime,
    action_node,
    action_node20,
    action_runtime,
    action_state_key: execution_nonce() + execution_nonce(),
    action_temp: root + "/.tmp",
    job_home: root + "/.home",
  }
  let completed = @async.handle_cancellation(() => {
    try {
      let request : @protocol.ExecutionRequest = {
        version: @protocol.version,
        execution_id: runtime.execution_id,
      }
      let state = runtime.request("start", ToJson::to_json(request))
      guard state.state == "running" || state.cancel_requested else {
        raise Stopped("lost")
      }
      guard parse_runner_int64(state.log_sequence) == 0L else {
        raise Stopped("lost")
      }
      runtime.check_live()
      runtime.phase = "workspace"
      @fs.mkdir(runtime.job_home, permission=0o700)
      @fs.mkdir(runtime.action_temp, permission=0o700)
      let moon_home = runtime.job_home + "/.moon"
      @fs.mkdir(moon_home, permission=0o700)
      for entry in ["bin", "lib", "include", "config.json"] {
        let installed = (if @platform.windows() {
            "C:/moonhub/moon/"
          } else {
            "/opt/moon/"
          }) +
          entry
        if !@platform.windows() && @fs.exists(installed) {
          @fs.symlink(target=installed, moon_home + "/" + entry)
        }
      }
      @async.any([
        () => {
          let implicit_checkout = assignment.job.permissions.allows(Source) &&
            !assignment.job.steps.any(step => step.kind.is_checkout())
          if implicit_checkout &&
            (implicit_source is Some(_) || source is Some(_)) {
            runtime.phase = "checkout"
            runtime.phase_started = monotonic_ms()
            try {
              if backend == Node && implicit_source is Some(fetch) {
                let archive = scratch + "/source.tar.gz"
                @async.with_timeout(30000, () => fetch(archive))
                runtime.check_live()
                runtime.extract_source(archive)
              } else {
                runtime.checkout(scratch, source)
              }
            } catch {
              Stopped(reason) => raise Stopped(reason)
              Rejected(code) if code < 400 ||
                code >= 500 ||
                [401, 408, 409, 425, 429].contains(code) => {
                runtime.communication_error("checkout", Rejected(code))
                raise Stopped("lost")
              }
              err if err is (TransportFailure | InvalidResponse) => {
                runtime.communication_error("checkout", err)
                raise Stopped("lost")
              }
              Rejected(code) => {
                runtime.communication_error("checkout", Rejected(code))
                runtime.upload(
                  "",
                  "stderr",
                  "runner: source archive request rejected (HTTP \{code})\n",
                )
                raise Stopped("failure")
              }
              ServiceFailure(code, detail) => {
                runtime.communication_error(
                  "checkout",
                  ServiceFailure(code, detail),
                )
                runtime.upload(
                  "",
                  "stderr",
                  "runner: source archive service failed (HTTP \{code}): " +
                  detail[:Int32::min(detail.length(), 1024)].to_owned() +
                  "\n",
                )
                raise Stopped("failure")
              }
              err => {
                if err is @async.TimeoutError {
                  runtime.record("checkout", CheckoutTimeout, limit_ms=30000)
                } else if !@async.is_being_cancelled() {
                  runtime.record("checkout", Internal)
                }
                runtime.upload("", "stderr", "runner: source checkout failed\n")
                raise Stopped("failure")
              }
            }
          }
          runtime.check_live()
          runtime.execute_steps(scratch, source, moonbit_installer)
        },
        () => runtime.monitor(),
      ])
    } catch {
      Stopped(reason) => reason
      _ => "lost"
    }
  })
  let outcome = completed.unwrap_or("cancelled")
  let report = @async.protect_from_cancel(() => {
    if outcome == "timed_out" {
      let mut step_limit = 0
      for step in assignment.job.steps {
        if step.id == runtime.current_step {
          step_limit = step.timeout_minutes * 60000
        }
      }
      if monotonic_ms() >= runtime.deadline ||
        (step_limit == 0 && runtime.phase != "checkout") {
        runtime.record(
          runtime.phase,
          JobTimeout,
          limit_ms=assignment.job.timeout_minutes * 60000,
        )
      } else if runtime.phase == "checkout" {
        runtime.record("checkout", CheckoutTimeout, limit_ms=30000)
      } else {
        runtime.record(runtime.phase, StepTimeout, limit_ms=step_limit)
      }
    } else if outcome == "lost" &&
      (
        runtime.events.is_empty() ||
        runtime.events.last() is Some({ kind: ProcessExit, .. })
      ) {
      runtime.record(
        runtime.phase,
        if monotonic_ms() >= runtime.lease_until {
          LeaseLost
        } else {
          Internal
        },
      )
    }
    runtime.phase_started = monotonic_ms()
    let cleanup_ok = try {
      runtime.cleanup_processes(outcome)
      true
    } catch {
      _ => false
    }
    @fs.rmdir(scratch, recursive=true) catch {
      _ => runtime.record("scratch", CleanupFailed, outcome~)
    }
    let mut outcome = if cleanup_ok { outcome } else { "lost" }
    runtime.reporting_until = monotonic_ms() + 3000L
    let retries = []
    runtime.phase_started = monotonic_ms()
    for i, step in runtime.steps {
      let exit = @protocol.StepExitCode::new(-1)
      let progress : @protocol.StepProgress = match step.progress {
        Reported(Running) =>
          match outcome {
            "cancelled" => Reported(Finished(Cancelled(exit)))
            "timed_out" => Reported(Finished(TimedOut(exit)))
            "failure" => Reported(Finished(Failure(exit)))
            _ => Lost
          }
        Pending => Reported(Finished(Skipped))
        other => other
      }
      runtime.steps[i] = { ..step, progress, }
      // Only replay steps that entered step_state. The coordinator skips
      // untouched rows atomically when it terminates the attempt.
      if !(step.progress is Pending) &&
        progress is Reported(report) &&
        !(report is Finished(Success)) {
        retries.push(@protocol.StepRequest::{
          version: @protocol.version,
          step_id: step.step_id,
          report,
        })
      }
    }
    if outcome == "lost" {
      runtime.send_pending()
      return @protocol.RunnerCompletion::{
        conclusion: outcome,
        reported: false,
        diagnostics: runtime.fallback(),
        steps: runtime.steps,
      }
    }
    // Metadata/completion are safe to replay; scripts never are. Allow a short
    // final reporting window without keeping any execution processes alive.
    @async.with_task_group(group => {
      // Leaving this group cancels any upload still running before complete.
      let pending = group.spawn(no_wait=true, () => runtime.send_pending())
      for request in retries {
        runtime.current_step = request.step_id
        ignore(runtime.request("steps", ToJson::to_json(request))) catch {
          _ => ()
        }
      }
      runtime.current_step = ""
      runtime.shell = None
      runtime.wait_for_diagnostics(pending~)
    })
    let request : @protocol.CompleteRequest = {
      version: @protocol.version,
      conclusion: outcome,
      last_log_sequence: runtime.sequence.to_string(),
      outputs: runtime.job_outputs,
    }
    let body = ToJson::to_json(request)
    let state = Some(runtime.request("complete", body)) catch {
      Rejected(400) if !runtime.job_outputs.is_empty() => {
        // A definitive rejection did not commit the original completion. The
        // shared run output budget is unknown to the runner, so terminate as
        // failure without outputs instead of leaving an executed attempt live.
        // Never change payload after a conflict or an ambiguous transport error.
        outcome = "failure"
        runtime.upload(
          "", "stderr", "runner: coordinator rejected job outputs; reporting failure without outputs\n",
        ) catch {
          _ => ()
        }
        runtime.wait_for_diagnostics()
        let rejected : @protocol.CompleteRequest = {
          version: @protocol.version,
          conclusion: outcome,
          last_log_sequence: runtime.sequence.to_string(),
          outputs: Map([]),
        }
        Some(runtime.request("complete", ToJson::to_json(rejected))) catch {
          _ => None
        }
      }
      _ => None
    }
    if !(state is Some({ state: "completed", .. })) {
      if !(runtime.events.last() is Some({ phase: "complete", .. })) {
        runtime.record("complete", Unconfirmed)
      }
      runtime.send_pending()
    }
    match state {
      Some(state) if state.state == "completed" =>
        @protocol.RunnerCompletion::{
          conclusion: state.conclusion,
          reported: true,
          diagnostics: None,
          steps: runtime.steps,
        }
      _ =>
        @protocol.RunnerCompletion::{
          conclusion: outcome,
          reported: false,
          diagnostics: runtime.fallback(),
          steps: runtime.steps,
        }
    }
  })
  if completed is None {
    @async.pause()
  }
  report
}

///|
pub async fn run(
  assignment : @protocol.Assignment,
  token : String,
  options : Options,
  action_node~ : String = default_action_node(),
  action_node20~ : String = default_action_node20(),
  action_runtime~ : String = default_action_runtime(),
) -> Report {
  guard token.length() == 64 &&
    token.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise InvalidConfiguration("invalid attempt credential")
  }
  validate_server(options.server, options.allow_http)
  let attempt_id = assignment.attempt_id
  let attempts = Map([])
  let post = (operation, body, until) => {
    post_retry(
      options.server,
      attempt_id,
      token,
      operation,
      body,
      until,
      attempts,
    )
  }
  execute_assignment(
    validate_assignment(assignment, options),
    post,
    attempts~,
    send_event=request => {
      let client = @http.Client(options.server)
      defer client.close()
      ignore(
        client.post(
          "/-/runner-api/v1/attempts/\{attempt_id}/diagnostics",
          ToJson::to_json(request).stringify(),
          extra_headers={
            "Authorization": "Bearer " + token,
            "Content-Type": "application/json",
          },
        ),
      )
    },
    action_node~,
    action_node20~,
    action_runtime~,
    secrets=request => fetch_secrets(options.server, attempt_id, token, request),
    artifacts=request => {
      fetch_action_grant(
        options.server,
        attempt_id,
        token,
        "artifact-runtime",
        ToJson::to_json(request),
      )
    },
    dependencies=request => {
      fetch_action_grant(
        options.server,
        attempt_id,
        token,
        "dependency-runtime",
        ToJson::to_json(request),
      )
    },
    api=request => {
      fetch_action_grant(
        options.server,
        attempt_id,
        token,
        "api-runtime",
        ToJson::to_json(request),
      )
    },
    oidc=request => {
      fetch_action_grant(
        options.server,
        attempt_id,
        token,
        "oidc-runtime",
        ToJson::to_json(request),
      )
    },
    source=() => fetch_source(options.server, attempt_id, token),
    implicit_source=path => {
      fetch_implicit_source(options.server, attempt_id, token, path)
    },
    source_runtime=request => {
      fetch_action_grant(
        options.server,
        attempt_id,
        token,
        "source-runtime",
        ToJson::to_json(request),
      )
    },
  )
}

///|
fn valid_secret_env_name(name : String) -> Bool {
  !name.is_empty() &&
  name.length() <= 100 &&
  name.get_char(0) is Some(first) &&
  (first.is_ascii_alphabetic() || first == '_') &&
  name
  .iter()
  .all(ch => ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '_') &&
  !["MOONHUB_", "GITHUB_", "RUNNER_", "LD_", "DYLD_"].any(prefix => {
    name.to_upper().has_prefix(prefix)
  }) &&
  ![
    "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "NODE_OPTIONS", "ACTIONS_RUNTIME_TOKEN",
    "ACTIONS_RESULTS_URL", "ACTIONS_RUNTIME_URL", "ACTIONS_CACHE_URL", "ACTIONS_CACHE_SERVICE_V2",
    "ACTIONS_CACHE_MODE", "ACTIONS_ID_TOKEN_REQUEST_URL", "ACTIONS_ID_TOKEN_REQUEST_TOKEN",
  ].contains(name.to_upper())
}

///|
fn default_action_node() -> String {
  if @platform.windows() {
    "C:/moonhub/bin/node.exe"
  } else {
    "/usr/local/bin/node"
  }
}

///|
fn default_action_node20() -> String {
  if @platform.windows() {
    "C:/moonhub/bin/node20.exe"
  } else {
    "/opt/actions/node20/bin/node"
  }
}

///|
fn default_action_runtime() -> String {
  if @platform.windows() {
    "C:/moonhub/actions/runtime.mjs"
  } else {
    "/usr/local/lib/moonhub/actions/runtime.mjs"
  }
}
