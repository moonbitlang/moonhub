///|
fn confirm_worker_update(json : Json) -> Unit raise {
  let confirmation : @protocol.VersionResponse = @json.from_json(json)
  guard confirmation.version == @protocol.version else {
    raise InvalidConfiguration("Unexpected worker acknowledgement version.")
  }
}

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
    guard @client_io.read_limited(client, 1048576) is Some(bytes) else {
      raise InvalidConfiguration("Control response too large.")
    }
    @json.parse(@utf8.decode(bytes))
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
  if base.mode == WindowsVM {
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
  if base.mode == WindowsVM {
    run_windows_vm_worker(base, token)
    return
  }
  if base.mode == LinuxCI && @fs.exists("/etc/moonhub/linux-vm") {
    run_linux_vm_worker(base, token)
    return
  }
  let workspace : Ref[PreparedWorkspace?] = Ref(None)
  let release_workspace : async () -> Unit = () => {
    if workspace.val is Some(prepared) {
      cleanup_workspace(base, prepared.container, prepared.volume)
      workspace.val = None
    }
  }
  let capabilities = Ref([])
  run_backend_worker(base, token, {
    capabilities,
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
      capabilities.val = ensure_runner_image(current)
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
// A historical task owns no worker state. Only the main loop may accept its
// result, after comparing the revision, current profiles and candidate cursor.
priv struct HistoricalPreparation {
  revision : String
  current : Array[(String, @environment.Definition)]
  cursor : String
  profile : @environment.Profile
  task : @async.Task[Array[String]?]
}

///|
async fn prepare_historical(
  options : Options,
  environment : @environment.Definition,
  prepare~ : async (Options) -> Unit = options => prepare_runner_image(options),
  timeout_ms~ : Int32 = 60000,
  verify~ : async (Options, @environment.Definition?) -> Array[String] = probe_image,
) -> Array[String]? {
  Some(
    @async.with_timeout(timeout_ms, () => {
      prepare(options)
      verify(options, Some(environment))
    }),
  ) catch {
    CleanupFailure => raise CleanupFailure
    _ => None
  }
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
  let profile_capabilities : Map[String, Array[String]] = Map([])
  let mut claim_cursor = 0
  let mut new_history = false
  let latest : Ref[@protocol.WorkerSnapshot?] = Ref(None)
  let historical : Ref[HistoricalPreparation?] = Ref(None)
  let historical_retry_at = Ref(0L)
  let historical_canceling = Ref(false)
  let cancel_history : async () -> Unit = () => {
    if historical_canceling.val {
      while historical_canceling.val {
        @async.sleep(1)
      }
      return
    }
    historical_canceling.val = true
    defer {
      historical_canceling.val = false
    }
    if historical.val is Some(pending) {
      pending.task.cancel()
      ignore(pending.task.wait()) catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      }
      historical.val = None
    }
  }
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
          if historical.val is Some(pending) &&
            (
              response.draining ||
              response.paused ||
              pending.revision != response.config_revision ||
              pending.current !=
              response.environments
              .unwrap_or([])
              .map(profile => (profile.id, profile.environment))
            ) {
            cancel_history()
          }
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
    // Join preparation before backend cleanup, including on cancellation.
    defer @async.protect_from_cancel(() => {
      cancel_history()
      (backend.cleanup)()
    })
    (backend.initialize)()
    let current = Ref(base)
    let prepared = Ref(false)
    for ;; {
      guard latest.val is Some(snapshot) else {
        @async.sleep(500)
        continue
      }
      let profiles = snapshot.environments.unwrap_or([])
      let identity = profiles.map(profile => (profile.id, profile.environment))
      if historical.val is Some(pending) &&
        (
          snapshot.draining ||
          snapshot.paused ||
          pending.revision != snapshot.config_revision ||
          pending.current != identity ||
          pending.cursor != historical_after.val
        ) {
        cancel_history()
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
      if !prepared.val ||
        applied.val != snapshot.config_revision ||
        profiles.map(profile => (profile.id, profile.environment)) !=
        environments.val
        .filter(profile => profiles.any(value => value.id == profile.id))
        .map(profile => (profile.id, profile.environment)) {
        state.val = "starting"
        current.val = configured_options(base, snapshot.config)
        profile_capabilities.clear()
        claim_cursor = 0
        new_history = false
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
            prepare_runner_image(selected)
            profile_capabilities[profile.id] = probe_image(
              selected,
              Some(profile.environment),
            )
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
      // Preparation and cancellation can yield to a newer control response.
      // Re-read it before accepting a result or starting another history task.
      if latest.val is Some(observed) &&
        (
          observed.config_revision != snapshot.config_revision ||
          observed.environments
          .unwrap_or([])
          .map(profile => (profile.id, profile.environment)) !=
          identity ||
          observed.paused != snapshot.paused ||
          observed.draining
        ) {
        continue
      }
      if !historical_canceling.val &&
        historical.val is Some(pending) &&
        pending.task.try_wait() is Some(success) {
        historical.val = None
        if success is Some(actual) {
          for previous in environments.val {
            if !profiles.any(profile => profile.id == previous.id) {
              profile_capabilities.remove(previous.id)
            }
          }
          profile_capabilities[pending.profile.id] = actual
          environments.val = profiles + [pending.profile]
          new_history = true
        }
        historical_after.val = pending.profile.id
        historical_retry_at.val = @env.now().reinterpret_as_int64() +
          base.poll_ms.to_int64()
      }
      // Start at most one preparation without delaying current readiness or a
      // claim. Stale heartbeat candidates must not move the history cursor back.
      if backend.os == "linux" &&
        base.execution_mode() is None &&
        !profiles.is_empty() &&
        !snapshot.paused &&
        !historical_canceling.val &&
        historical.val is None &&
        @env.now().reinterpret_as_int64() >= historical_retry_at.val &&
        (
          snapshot.historical_environment_after is None ||
          snapshot.historical_environment_after == Some(historical_after.val)
        ) &&
        snapshot.historical_environment is Some(profile) {
        if environments.val.any(value => value.id == profile.id) {
          // A prepared candidate must still advance rotation to other queued
          // versions, even while its own job is waiting for a claim.
          historical_after.val = profile.id
        } else {
          let selected = {
            ..current.val,
            runner_image: profile.environment.image,
          }
          let task = group.spawn(() => {
            prepare_historical(selected, profile.environment)
          })
          historical.val = Some({
            revision: applied.val,
            current: identity,
            cursor: historical_after.val,
            profile,
            task,
          })
        }
      }
      if base.execution_mode() is Some(_) &&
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
        cancel_history()
        state.val = "starting"
        break
      }
      if ready.paused || ready.config_revision != applied.val {
        cancel_history()
        @async.sleep(base.poll_ms)
        continue
      }
      if base.execution_mode() is Some(_) &&
        ready.isolation_revision != Some(applied.val) {
        @async.sleep(base.poll_ms)
        continue
      }
      // A claim describes one capability set. Rotate through prepared images
      // and let the server choose among all profiles with identical features.
      let (capabilities, eligible) = if environments.val.is_empty() {
        (backend.capabilities.val, environments.val)
      } else {
        let index = if new_history {
          // Offer newly prepared history before the next rotation replaces it.
          new_history = false
          environments.val.length() - 1
        } else {
          let index = claim_cursor % environments.val.length()
          claim_cursor = index + 1
          index
        }
        let supported = profile_capabilities[environments.val[index].id]
        (
          supported,
          environments.val.filter(profile => {
            profile_capabilities[profile.id] == supported
          }),
        )
      }
      // A claim can already be committed on the server while its response is
      // still in flight. Preserve that pending claim when a ready heartbeat
      // conflicts with the newly busy server-side worker.
      claiming.val = true
      let assignment = claim(
        current.val,
        token,
        capabilities,
        runner_os=backend.os,
        environments=Some(eligible.map(profile => profile.id)),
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
          guard eligible.any(profile => {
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
      } else {
        @async.sleep(base.poll_ms)
      }
    }
    cancel_history()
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
