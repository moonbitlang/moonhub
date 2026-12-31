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
    let client = @http.ClientConnection(server)
    defer client.close()
    let response = client
      ..request(Post, "/-/runner-api/v1" + path, extra_headers={
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      })
      ..write(@utf8.encode(body.stringify()))
      .end_request()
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
  match base.mode {
    WindowsVM => run_windows_vm_worker(base, token)
    LinuxVM => run_linux_vm_worker(base, token)
    MacOSVM | MacOSLocalVM =>
      raise InvalidConfiguration("macOS VM workers require the Tart executor.")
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
  let latest : Ref[@protocol.WorkerSnapshot?] = Ref(None)
  @platform.private_directory(base.workspace_root)
  errdefer (@async.protect_from_cancel(() => {
    let request : @protocol.WorkerSyncRequest = {
      historical_environment_after: None,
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
          historical_environment_after: None,
          environment_protocol: Some(2),
          environments: Some([]),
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
    defer @async.protect_from_cancel(() => (backend.cleanup)())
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
      if snapshot.paused {
        state.val = "starting"
        if prepared.val {
          (backend.cleanup)()
          prepared.val = false
        }
        @async.sleep(base.poll_ms)
        continue
      }
      if !prepared.val || applied.val != snapshot.config_revision {
        state.val = "starting"
        guard snapshot.environments.unwrap_or([]).is_empty() else {
          raise InvalidConfiguration(
            "Use provider labels for VM distributions. Legacy task environments cannot be prepared by VM workers.",
          )
        }
        current.val = configured_options(base, snapshot.config)
        (backend.prepare)(current.val)
        applied.val = snapshot.config_revision
        prepared.val = true
      }
      // Preparation may yield to a newer control response.
      if latest.val is Some(observed) &&
        (
          observed.config_revision != snapshot.config_revision ||
          observed.paused ||
          observed.draining
        ) {
        continue
      }
      if base.single_use && snapshot.isolation_revision != Some(applied.val) {
        @async.sleep(base.poll_ms)
        continue
      }
      (backend.health)()
      state.val = "starting"
      (backend.prepare_claim)(current.val)
      state.val = "ready"
      // Acknowledge readiness only after both cleanup and configuration finish.
      let request : @protocol.WorkerSyncRequest = {
        historical_environment_after: None,
        environment_protocol: Some(2),
        environments: Some([]),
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
      if base.single_use && ready.isolation_revision != Some(applied.val) {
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
        backend.capabilities.val,
        runner_os=backend.os,
        environments=Some([]),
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
        state.val = "busy"
        if base.single_use {
          @fs.write_text(
            base.workspace_root + "/ci-consumed",
            claimed.assignment.attempt_id,
            create_mode=@fs.CreateNew,
            permission=0o600,
          )
        }
        let events : Array[@protocol.Diagnostic] = []
        (backend.execute)(
          current.val,
          claimed.assignment,
          claimed.attempt_token,
          events,
        ) catch {
          err => {
            state.val = "failed"
            if events.is_empty() {
              events.push(
                @protocol.Diagnostic::new(
                  Worker,
                  1,
                  "dispatch",
                  if err is @async.TimeoutError {
                    Watchdog
                  } else {
                    HostFailure
                  },
                ),
              )
            }
            // A guest cannot introduce free-form text via a fabricated step ID.
            let events = events.filter(event => {
              event.step_id.is_empty() ||
              claimed.assignment.job.steps.any(step => step.id == event.step_id)
            })
            report_worker_events(
              current.val,
              claimed.assignment.attempt_id,
              token,
              events,
            )
            if err is InvalidConfiguration(message) {
              raise InvalidConfiguration(message)
            }
            raise CleanupFailure
          }
        }
        if base.single_use {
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
    (backend.cleanup)()
    state.val = "drained"
    let request : @protocol.WorkerSyncRequest = {
      historical_environment_after: None,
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
    group.return_immediately()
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
