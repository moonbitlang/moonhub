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
  attempt_token : String,
  docker_diagnostics~ : Bool = false,
) -> AssignmentResult {
  @async.with_timeout(
    timeout,
    () => {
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
        let output = group.spawn(() => read_bounded(stdout, 65536))
        let diagnostic = group.spawn(() => read_bounded(stderr, 8192))
        group.spawn_bg(() => {
          stdin_writer.write(attempt_token + "\n")
          stdin_writer.close()
        })
        let code = process.wait()
        let output = output.wait()
        let diagnostic_text = diagnostic.wait()
        if docker_diagnostics && code != 0 && !diagnostic_text.trim().is_empty() {
          println(
            "pipeline provider: docker: \{diagnostic_text.replace_all(old=attempt_token, new="[REDACTED]").trim()}",
          )
        }
        let report : @protocol.RunnerCompletion = @json.from_json(
          @json.parse(output.trim()),
        ) catch {
          _ =>
            raise InvalidConfiguration(
              "Runner process did not return a completion report.",
            )
        }
        let reported = report.reported
        if !reported {
          // Keep provider logs generic: Docker diagnostics can contain user output.
          println("pipeline provider: runner returned an unconfirmed result")
        }
        { code, reported, }
      })
    },
    error=Stopped,
  )
}
