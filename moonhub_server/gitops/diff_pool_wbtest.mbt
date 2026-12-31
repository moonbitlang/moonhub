///|
let diff_worker_bin = "../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe"

///|
async test "serve reads consecutive frames, rejects partial frames and exits at frame boundaries" {
  let request = Json(diff_test_request()).stringify()
  let length = @utf8.encode(request).length()
  // Pad the second JSON payload beyond the pipe's read buffer.
  let padding = " ".repeat(131072)
  let frames = "\{length}\n\{request}\{length + padding.length()}\n\{padding}\{request}"
  let limit = @diff_protocol.result_limit
  let response = bounded_process(diff_worker_bin, [], request, limit)
  let expected = "\{response.length()}\n\{diff_text(response)}"
  let output = bounded_process(
    diff_worker_bin,
    ["--serve"],
    frames,
    2 * (limit + 32),
  )
  assert_eq(diff_text(output), expected + expected)
  for input in ["123", "3\n{}", "0\n", "\{@diff_protocol.request_limit + 1}\n"] {
    try
      ignore(bounded_process(diff_worker_bin, ["--serve"], input, limit))
    catch {
      DiffFailure(message) => assert_true(message.contains("subprocess failed"))
      err => raise err
    } noraise {
      _ => fail("worker accepted incomplete or invalid frame")
    }
  }
}

///|
async test "pool retires a worker after its final permitted exchange" {
  @async.with_task_group(group => {
    let executor = DiffExecutor::new(worker=diff_worker_bin)
    executor.attach_pool(group)
    defer executor.close_pool()
    executor.verify()
    let worker = executor.idle_workers[0]
    worker.uses = MAX_POOLED_WORKER_USES - 1
    executor.verify()
    assert_eq(worker.uses, MAX_POOLED_WORKER_USES)
    assert_true(executor.idle_workers.is_empty())
    executor.verify()
    assert_eq(executor.worker_spawns, 2L)
    assert_eq(executor.worker_reuses, 1L)
  })
}

///|
async test "persistent diff worker pool reuses a single warm process across sequential requests and scales cleanly" {
  @async.with_task_group(group => {
    let executor = DiffExecutor::new(
      worker=diff_worker_bin,
      concurrency=2,
      cache_limit_bytes=0L,
    )
    executor.attach_pool(group)
    defer executor.close_pool()
    executor.verify()
    assert_eq(executor.worker_spawns, 1L)
    assert_eq(executor.worker_reuses, 0L)
    for i = 0; i < 8; i = i + 1 {
      let idx = i
      let doc = executor.execute("seq-\{idx}", () => {
        protocol: @diff_protocol.protocol_version,
        old_path: "file_\{idx}.mbt",
        new_path: "file_\{idx}.mbt",
        old_source: Some("fn f() -> Int { \{idx} }\n"),
        new_source: Some("fn f() -> Int { \{idx + 1} }\n"),
        options: @diff_protocol.Options::new(),
      })
      assert_eq(doc.status, "changed")
    }
    assert_eq(executor.worker_spawns, 1L)
    assert_eq(executor.worker_reuses, 8L)
    assert_eq(executor.completed, 8)
    // Run 4 concurrent requests against concurrency=2; at most 2 workers spawn.
    let requests = Array::makei(4, idx => {
      async fn() {
        executor.execute("par-\{idx}", () => {
          protocol: @diff_protocol.protocol_version,
          old_path: "README.md",
          new_path: "README.md",
          old_source: Some("line \{idx}\n"),
          new_source: Some("line \{idx + 10}\n"),
          options: @diff_protocol.Options::new(mode="line"),
        })
      }
    })
    for doc in @async.all(requests) {
      assert_eq(doc.status, "changed")
    }
    assert_true(executor.worker_spawns <= 2L)
    assert_eq(executor.completed, 12)
  })
}

///|
async test "persistent diff worker pool recovers transparently when an idle worker exits or times out" {
  if @async.platform is Windows {
    return
  }
  @test_support.with_git_test_repo((root, _) => {
    // Fake worker that exits after handling one framed request.
    let one_shot = "\{root}/one-shot-serve.sh"
    write_worker_script(
      one_shot,
      "#!/bin/sh\nset -eu\nhead -c 131072 /dev/zero >&2\nIFS= read -r len\nbody=$(head -c \"$len\")\nresp=$(printf '%s' \"$body\" | '\{diff_worker_bin}')\nprintf '%s\\n%s' \"$(printf '%s' \"$resp\" | wc -c | tr -d ' ')\" \"$resp\"\nexit 0\n",
    )
    @async.with_task_group(group => {
      let executor = DiffExecutor::new(
        worker=one_shot,
        concurrency=1,
        deadline_ms=15000,
        cache_limit_bytes=0L,
      )
      executor.attach_pool(group)
      defer executor.close_pool()
      let first = executor.execute("r1", () => diff_test_request())
      assert_eq(first.status, "changed")
      assert_eq(executor.worker_spawns, 1L)
      // The first worker exited after replying; the second request transparently retries on a fresh worker.
      let second = executor.execute("r2", () => diff_test_request())
      assert_eq(second.status, "changed")
      assert_eq(executor.worker_spawns, 2L)

      // The next retry starts a child that will never answer.
      let pid_file = "\{root}/retry-pid"
      let replacement = "\{root}/replacement"
      write_cpu_worker_fixture(replacement, pid_file)
      @fs.rename(replacement, one_shot, replace=true)
      let request = group.spawn(() => {
        executor.execute("r3", () => diff_test_request())
      })
      let pid = await_worker_pid(pid_file)
      request.cancel()
      ignore(request.wait()) catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      }
      let code = @process.run(
          "kill",
          ["-0", pid],
          stdout=Collect,
          stderr=Collect,
        ).exit_code
      assert_true(code != 0)
      assert_eq(executor.worker_spawns, 3L)
      assert_true(executor.idle_workers.is_empty())
    })

    // Hung pooled worker must be killed cleanly on deadline expiration.
    let hung = "\{root}/hung-serve.sh"
    let pid_file = "\{root}/hung-pid"
    write_cpu_worker_fixture(hung, pid_file)
    @async.with_task_group(group => {
      let executor = DiffExecutor::new(
        worker=hung,
        concurrency=1,
        deadline_ms=2000,
        cache_limit_bytes=0L,
      )
      executor.attach_pool(group)
      defer executor.close_pool()
      let request = group.spawn(() => {
        try ignore(executor.execute("hang", () => diff_test_request())) catch {
          DiffFailure(message) => assert_true(message.contains("timed out"))
          err => raise err
        } noraise {
          _ => fail("hung pooled worker succeeded")
        }
      })
      let pid = await_worker_pid(pid_file)
      request.wait()
      let code = @process.run(
          "kill",
          ["-0", pid],
          stdout=Collect,
          stderr=Collect,
        ).exit_code
      assert_true(code != 0)
      assert_eq(executor.worker_spawns, 1L)
      assert_true(executor.idle_workers.is_empty())
    })
  })
}

///|
async test "fresh worker protocol failures are isolated and never retried" {
  if @async.platform is Windows {
    return
  }
  @test_support.with_executable_tmpdir("diff-invalid-", dir => {
    @async.with_task_group(group => {
      for
        i, (reply, reason) in [
          ("", "subprocess failed"),
          ("42", "subprocess failed"),
          ("4\nabc", "subprocess failed"),
          ("invalid\n", "invalid diff worker response"),
          ("\{@diff_protocol.result_limit + 1}\n", "output limit exceeded"),
        ] {
        let worker = "\{dir}/worker-\{i}"
        write_worker_script(
          worker,
          "#!/bin/sh\nIFS= read -r len\nhead -c \"$len\" >/dev/null 2>&1\nprintf '%s' '\{reply}'\n",
        )
        let executor = DiffExecutor::new(worker~, deadline_ms=15000)
        executor.attach_pool(group)
        defer executor.close_pool()
        try executor.verify() catch {
          DiffFailure(message) =>
            assert_true(
              message.contains(reason),
              msg="case \{i}: expected '\{reason}', got '\{message}'",
            )
          err => raise err
        } noraise {
          _ => fail("accepted invalid worker response")
        }
        assert_eq(executor.worker_spawns, 1L)
        assert_true(executor.idle_workers.is_empty())
      }
      // A fresh worker that exits immediately without reading stdin must surface
      // DiffFailure rather than a raw EPIPE OSError.
      let immediate_exit = "\{dir}/worker-exit"
      write_worker_script(immediate_exit, "#!/bin/sh\nexit 1\n")
      let executor = DiffExecutor::new(worker=immediate_exit, deadline_ms=15000)
      executor.attach_pool(group)
      defer executor.close_pool()
      try executor.verify() catch {
        DiffFailure(message) =>
          assert_true(
            message.contains("subprocess failed"),
            msg="immediate exit: got '\{message}'",
          )
        err => raise err
      } noraise {
        _ => fail("accepted immediate-exit worker")
      }
      assert_eq(executor.worker_spawns, 1L)
      assert_true(executor.idle_workers.is_empty())
    })
  })
}
