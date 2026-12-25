///|
async fn read_bounded(
  reader : @process.ReadFromProcess,
  limit : Int32,
) -> String {
  let bytes : Array[Byte] = []
  while reader.read_some(max_len=4096) is Some(chunk) {
    // Continue draining a noisy subprocess after reaching the retained limit.
    for byte in chunk {
      if bytes.length() < limit {
        bytes.push(byte)
      }
    }
  }
  @utf8.decode_lossy(Bytes::from_array(bytes))
}

///|
async fn run_assignment_process(
  program : String,
  args : Array[String],
  environment : Map[String, String],
  timeout : Int32,
  attempt_token : String?,
  events : Array[@protocol.Diagnostic],
) -> Unit {
  @async.with_timeout(timeout, () => {
    // Reader handles must outlive their task group, including cancellation
    // of the child while an overlapped Windows read is pending.
    let (stdout, stdout_writer) = @process.read_from_process()
    defer stdout.close()
    let (stderr, stderr_writer) = @process.read_from_process()
    defer stderr.close()
    let (stdin, stdin_writer) = @process.write_to_process()
    defer stdin_writer.close()
    @async.with_task_group(group => {
      let process = @process.spawn(
        group,
        program,
        args,
        inherit_env=false,
        extra_env=environment,
        stdin~,
        stdout=stdout_writer,
        stderr=stderr_writer,
        cancel_handler=@process.graceful_cancel(timeout=15000),
      )
      let output = group.spawn(() => read_bounded(stdout, 65537))
      let diagnostic = group.spawn(() => read_bounded(stderr, 8192))
      group.spawn_bg(() => {
        if attempt_token is Some(token) {
          // A crashing executor may close stdin before reading its token.
          // Still collect its exit status and bounded protocol output.
          stdin_writer.write(token + "\n") catch {
            _ => ()
          }
        }
        stdin_writer.close()
      })
      let code = process.wait()
      let output = output.wait()
      ignore(diagnostic.wait())
      check_completion(output, code, events, windows=attempt_token is None)
    })
  })
}

///|
#derive(FromJson)
priv struct GuestResult {
  executor_code : Int32?
  task_result : Int32?
  error : String?
  completion : Json?
}

///|
fn check_completion(
  text : String,
  code : Int32,
  events : Array[@protocol.Diagnostic],
  windows~ : Bool = false,
  guest~ : Bool = false,
) -> Unit raise {
  let json = if @utf8.encode(text).length() > 65536 {
    Json::null()
  } else {
    @json.parse(text.trim()) catch {
      _ => Json::null()
    }
  }
  let details : GuestResult = if windows || guest {
    @json.from_json(json) catch {
      _ =>
        {
          executor_code: None,
          task_result: None,
          error: None,
          completion: None,
        }
    }
  } else {
    {
      executor_code: Some(code),
      task_result: None,
      error: None,
      completion: Some(json),
    }
  }
  let completion : @protocol.RunnerCompletion? = if details.completion
    is Some(body) {
    Some(@json.from_json(body)) catch {
      _ => None
    }
  } else {
    None
  }
  let mut phase = "executor"
  let kind : @protocol.DiagnosticKind = if windows &&
    (code != 0 || details.task_result is None || details.executor_code is None) {
    phase = "task"
    HostFailure
  } else if guest &&
    details.error is Some(reason) &&
    [
      "isolation", "workspace", "launcher", "assignment", "runtime", "identity",
      "payload", "spawn",
    ].contains(reason) {
    phase = reason
    GuestFailure
  } else if details.error == Some("watchdog") {
    Watchdog
  } else if completion is Some(report) &&
    ["success", "failure", "cancelled", "timed_out", "lost"].contains(
      report.conclusion,
    ) &&
    report.steps.length() <= 64 &&
    report.diagnostics.unwrap_or([]).length() <= 8 {
    if report.reported &&
      details.executor_code is Some(0 | 1) &&
      (!windows || details.task_result is Some(0 | 1)) &&
      (!guest || code == 0 || code == 1) {
      return
    }
    for event in report.diagnostics.unwrap_or([]) {
      if event.source is Executor && event.valid() {
        events.push(event)
      }
    }
    Unconfirmed
  } else if text.trim().is_empty() || details.error == Some("missing") {
    MissingCompletion
  } else {
    InvalidCompletion
  }
  events.push({
    ..@protocol.Diagnostic::new(Worker, 1, phase, kind),
    exit_code: details.executor_code,
    task_result: details.task_result,
  })
  raise CleanupFailure
}

///|
async fn report_worker_events(
  options : Options,
  id : String,
  token : String,
  events : Array[@protocol.Diagnostic],
) -> Unit {
  @async.with_timeout(1000, () => {
    for event in events {
      let event = if event.source is Worker {
        {
          ..event,
          platform: Some(@platform.os() + "-" + @platform.architecture()),
        }
      } else {
        event
      }
      let request : @protocol.DiagnosticRequest = {
        version: @protocol.version,
        execution_id: None,
        event,
      }
      @async.with_timeout(500, () => {
        ignore(
          control_request(
            options.server,
            "/attempts/" + id + "/diagnostics",
            token,
            ToJson::to_json(request),
            allow_http=options.allow_http,
          ),
        )
      }) catch {
        _ => ()
      }
    }
  }) catch {
    _ => ()
  }
}
