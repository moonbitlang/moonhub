///|
pub async fn control_request(
  server : String,
  path : String,
  token : String,
  body : Json,
  allow_http~ : Bool = false,
) -> Json {
  validate_origin(server, allow_http)
  @async.with_timeout(15000, () => {
    let client = @http.Client(server)
    defer client.close()
    let response = client.post("/-/runner-api/v1" + path, body.stringify(), extra_headers={
      "Authorization": "Bearer " + token,
      "Content-Type": "application/json",
    })
    guard response.code == 200 else { raise Rejected(response.code) }
    let bytes : Array[Byte] = []
    while client.read_some(max_len=4096) is Some(chunk) {
      guard bytes.length() + chunk.length() <= 1048576 else {
        raise InvalidConfiguration("Control response too large.")
      }
      for byte in chunk {
        bytes.push(byte)
      }
    }
    @json.parse(@utf8.decode(Bytes::from_array(bytes)))
  })
}

///|
fn configured_options(
  base : Options,
  config : Map[String, String],
) -> Options raise ProviderError {
  guard config.get("execution_mode") == base.execution_mode() else {
    raise InvalidConfiguration(
      "Worker execution mode differs from its bootstrap.",
    )
  }
  if base.windows_vm {
    validate_options(base)
    return base
  }
  let memory = config.get("memory_mib").unwrap_or("4096")
  let cpus = config.get("cpus").unwrap_or("2")
  guard @protocol.parse_decimal(memory) is Some(mem) &&
    mem >= 256L &&
    mem <= 1048576L &&
    @protocol.parse_decimal(cpus) is Some(cpu) &&
    cpu >= 1L &&
    cpu <= 256L else {
    raise InvalidConfiguration("Invalid task limits.")
  }
  let image = config.get("runner_image").unwrap_or(base.runner_image)
  let options = { ..base, runner_image: image, memory: memory + "m", cpus, }
  validate_options(options)
  options
}

///|
pub async fn run_worker(base : Options, token : String) -> Unit {
  if base.windows_vm {
    run_windows_vm_worker(base, token)
    return
  }
  let workspace : Ref[PreparedWorkspace?] = Ref(None)
  let release_workspace : async () -> Unit = () => {
    if workspace.val is Some(prepared) {
      cleanup_workspace(base, prepared.container, prepared.volume)
      workspace.val = None
    }
  }
  run_backend_worker(base, token, {
    os: if @platform.windows() {
      "windows"
    } else {
      "linux"
    },
    fresh_each_job: false,
    initialize: () => {
      wait_for_docker(base)
      cleanup_stale_containers(base)
      cleanup_stale_workspaces(base)
    },
    prepare: current => {
      release_workspace()
      ensure_runner_image(current)
    },
    prepare_claim: current => {
      if @platform.windows() && workspace.val is None {
        workspace.val = Some(prepare_workspace(current))
      }
    },
    health: () => if @platform.windows() { wait_for_docker(base) },
    execute: (current, assignment, credential) => {
      let prepared = workspace.val
      workspace.val = None
      execute_assignment(current, assignment, credential, workspace=prepared)
    },
    cleanup: release_workspace,
  })
}

///|
async fn run_backend_worker(
  base : Options,
  token : String,
  backend : WorkerBackend,
) -> Unit {
  validate_origin(base.server, base.allow_http)
  let state = Ref("starting")
  let claiming = Ref(false)
  let applied = Ref("0")
  let environments : Ref[Array[@environment.Profile]] = Ref([])
  let historical_after = Ref("0")
  let latest : Ref[@protocol.WorkerSnapshot?] = Ref(None)
  @platform.private_directory(base.workspace_root)
  errdefer (@async.protect_from_cancel(() => {
    let request : @protocol.WorkerSyncRequest = {
      historical_environment_after: Some(historical_after.val),
      environment_protocol: Some(2),
      environments: None,
      version: 1,
      state: "failed",
      applied_revision: applied.val,
    }
    ignore(
      control_request(
        base.server,
        "/workers/sync",
        token,
        ToJson::to_json(request),
        allow_http=base.allow_http,
      ),
    )
  }) catch {
    _ => ()
  })
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      for ;; {
        let request : @protocol.WorkerSyncRequest = {
          historical_environment_after: Some(historical_after.val),
          environment_protocol: Some(2),
          environments: Some(environments.val.map(profile => profile.id)),
          version: 1,
          state: state.val,
          applied_revision: applied.val,
        }
        try {
          let response : @protocol.WorkerSnapshot = @json.from_json(
            control_request(
              base.server,
              "/workers/sync",
              token,
              ToJson::to_json(request),
              allow_http=base.allow_http,
            ),
          )
          latest.val = Some(response)
        } catch {
          // A retired worker cannot recover with the same identity (for example
          // after a sleeping PC missed its heartbeat window). Let the host
          // supervisor restart and enroll a fresh worker instead of retrying forever.
          Rejected(code) if permanent_worker_rejection(
              code,
              request.state,
              state.val,
              claiming.val,
            ) => raise Rejected(code)
          _ => ()
        }
        @async.sleep(5000)
      }
    })
    defer @async.protect_from_cancel(backend.cleanup)
    (backend.initialize)()
    let current = Ref(base)
    let prepared = Ref(false)
    for ;; {
      guard latest.val is Some(snapshot) else {
        @async.sleep(500)
        continue
      }
      if snapshot.draining {
        state.val = "starting"
        break
      }
      if snapshot.paused &&
        !(backend.os == "linux" && base.execution_mode() is None) {
        state.val = "starting"
        if prepared.val {
          (backend.cleanup)()
          prepared.val = false
        }
        @async.sleep(base.poll_ms)
        continue
      }
      let profiles = snapshot.environments.unwrap_or([])
      if !prepared.val ||
        applied.val != snapshot.config_revision ||
        profiles.map(profile => profile.id) !=
        environments.val
        .filter(profile => profiles.any(value => value.id == profile.id))
        .map(profile => profile.id) {
        state.val = "starting"
        current.val = configured_options(base, snapshot.config)
        if !profiles.is_empty() {
          guard backend.os == "linux" && base.execution_mode() is None else {
            raise InvalidConfiguration(
              "Multiple environments require standard Linux containers.",
            )
          }
          let ready_profiles = []
          for profile in profiles {
            let selected = {
              ..current.val,
              runner_image: profile.environment.image,
            }
            (backend.prepare)(selected)
            verify_linux_environment(selected, profile.environment)
            ready_profiles.push(profile)
          }
          environments.val = ready_profiles
        } else {
          environments.val = []
          (backend.prepare)(current.val)
        }
        applied.val = snapshot.config_revision
        prepared.val = true
      }
      let mut historical_failed = false
      // Background heartbeats can arrive after a preparation advanced the
      // cursor. Only consume candidates selected for the current cursor.
      if (
          snapshot.historical_environment_after is None ||
          snapshot.historical_environment_after == Some(historical_after.val)
        ) &&
        snapshot.historical_environment is Some(profile) {
        if !environments.val.any(value => value.id == profile.id) {
          state.val = "starting"
          let selected = {
            ..current.val,
            runner_image: profile.environment.image,
          }
          try {
            (backend.prepare)(selected)
            verify_linux_environment(selected, profile.environment)
            environments.val = profiles + [profile]
          } catch {
            _ => historical_failed = true
          }
        }
        historical_after.val = profile.id
      }
      if (base.windows_vm || base.macos_vm) &&
        snapshot.isolation_revision != Some(applied.val) {
        @async.sleep(base.poll_ms)
        continue
      }
      (backend.health)()
      state.val = "starting"
      (backend.prepare_claim)(current.val)
      state.val = "ready"
      // Acknowledge readiness only after both cleanup and configuration finish.
      let request : @protocol.WorkerSyncRequest = {
        historical_environment_after: Some(historical_after.val),
        environment_protocol: Some(2),
        environments: Some(environments.val.map(profile => profile.id)),
        version: 1,
        state: "ready",
        applied_revision: applied.val,
      }
      let ready : @protocol.WorkerSnapshot = @json.from_json(
        control_request(
          base.server,
          "/workers/sync",
          token,
          ToJson::to_json(request),
          allow_http=base.allow_http,
        ),
      ) catch {
        Rejected(code) if code == 401 || code == 403 || code == 409 =>
          raise Rejected(code)
        _ => {
          @async.sleep(base.poll_ms)
          continue
        }
      }
      latest.val = Some(ready)
      if ready.draining {
        state.val = "starting"
        break
      }
      if ready.paused || ready.config_revision != applied.val {
        @async.sleep(base.poll_ms)
        continue
      }
      if base.execution_mode() is Some(_) &&
        ready.isolation_revision != Some(applied.val) {
        @async.sleep(base.poll_ms)
        continue
      }
      // A claim can already be committed on the server while its response is
      // still in flight. Preserve that pending claim when a ready heartbeat
      // conflicts with the newly busy server-side worker.
      claiming.val = true
      let assignment = claim(
        current.val,
        token,
        runner_os=backend.os,
        environments=Some(environments.val.map(profile => profile.id)),
      ) catch {
        Rejected(code) if code == 401 || code == 403 => raise Rejected(code)
        _ => {
          claiming.val = false
          @async.sleep(base.poll_ms)
          continue
        }
      }
      claiming.val = false
      if assignment is Some(claimed) {
        validate_assignment(claimed.assignment, runner_os=backend.os)
        let task_options = if claimed.assignment.environment
          is Some(environment) {
          guard environments.val.any(profile => {
            profile.environment.image == environment.image &&
            profile.environment.selector == environment.selector &&
            profile.environment.architecture == environment.architecture
          }) else {
            raise InvalidConfiguration(
              "Assigned environment was not prepared by this worker.",
            )
          }
          { ..current.val, runner_image: environment.image, }
        } else {
          guard environments.val.is_empty() else {
            raise InvalidConfiguration(
              "A multi-environment provider requires a pinned assignment.",
            )
          }
          current.val
        }
        state.val = "busy"
        if current.val.execution_mode() is Some(_) {
          @fs.write_file(
            base.workspace_root + "/ci-consumed",
            claimed.assignment.attempt_id,
            create_mode=@fs.CreateNew,
            permission=0o600,
          )
        }
        (backend.execute)(
          task_options,
          claimed.assignment,
          claimed.attempt_token,
        ) catch {
          InvalidConfiguration(message) => {
            state.val = "failed"
            raise InvalidConfiguration(message)
          }
          _ => {
            state.val = "failed"
            raise CleanupFailure
          }
        }
        if current.val.execution_mode() is Some(_) {
          break
        }
        // A completed job has consumed the prepared workspace. Replenish
        // resources before advertising standby or accepting another claim.
        state.val = "starting"
        if backend.fresh_each_job {
          prepared.val = false
        }
        if historical_failed {
          @async.sleep(base.poll_ms)
        }
      } else {
        @async.sleep(base.poll_ms)
      }
    }
    (backend.cleanup)()
    state.val = "drained"
    let request : @protocol.WorkerSyncRequest = {
      historical_environment_after: Some(historical_after.val),
      environment_protocol: Some(2),
      environments: None,
      version: 1,
      state: state.val,
      applied_revision: applied.val,
    }
    ignore(
      control_request(
        base.server,
        "/workers/sync",
        token,
        ToJson::to_json(request),
        allow_http=base.allow_http,
      ),
    )
    group.return_immediately(())
  })
}

///|
fn permanent_worker_rejection(
  code : Int32,
  sent_state : String,
  current_state : String,
  claiming : Bool,
) -> Bool {
  code == 401 ||
  code == 403 ||
  // The server may have accepted a claim before the client receives it. A
  // heartbeat conflict during that request or its job must not interrupt work.
  (
    code == 409 &&
    !claiming &&
    current_state != "busy" &&
    sent_state == current_state
  )
}
