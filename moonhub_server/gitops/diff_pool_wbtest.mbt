///|
async test "persistent diff worker pool reuses a single warm process across sequential requests and scales cleanly" {
  let worker = "../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe"
  @async.with_task_group(group => {
    let executor = DiffExecutor::new(
      worker~,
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
    @async.with_task_group(batch => {
      let tasks = []
      for i = 0; i < 4; i = i + 1 {
        let idx = i
        tasks.push(
          batch.spawn(() => {
            executor.execute("par-\{idx}", () => {
              protocol: @diff_protocol.protocol_version,
              old_path: "README.md",
              new_path: "README.md",
              old_source: Some("line \{idx}\n"),
              new_source: Some("line \{idx + 10}\n"),
              options: @diff_protocol.Options::new(mode="line"),
            })
          }),
        )
      }
      for task in tasks {
        assert_eq(task.wait().status, "changed")
      }
    })
    assert_true(executor.worker_spawns <= 2L)
    assert_eq(executor.completed, 12)
  })
}

///|
async test "persistent diff worker pool recovers transparently when an idle worker exits or times out" {
  if @async.platform is Windows {
    return
  }
  let real_worker = "../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe"
  @test_support.with_git_test_repo((root, _) => {
    // Fake worker that exits after handling one framed request.
    let one_shot = "\{root}/one-shot-serve.sh"
    @fs.write_file(
      one_shot,
      "#!/bin/sh\nset -eu\nIFS= read -r len\nbody=$(dd bs=1 count=\"$len\" 2>/dev/null)\nresp=$(printf '%s' \"$body\" | '\{real_worker}')\nprintf '%s\\n%s' \"$(printf '%s' \"$resp\" | wc -c | tr -d ' ')\" \"$resp\"\nexit 0\n",
      permission=0o700,
    )
    @async.with_task_group(group => {
      let executor = DiffExecutor::new(
        worker=one_shot,
        concurrency=1,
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
    })

    // Hung pooled worker must be killed cleanly on deadline expiration.
    let hung = "\{root}/hung-serve.sh"
    let pid_file = "\{root}/hung-pid"
    write_cpu_worker_fixture(hung, pid_file)
    @async.with_task_group(group => {
      let executor = DiffExecutor::new(
        worker=hung,
        concurrency=1,
        deadline_ms=200,
        cache_limit_bytes=0L,
      )
      executor.attach_pool(group)
      defer executor.close_pool()
      try ignore(executor.execute("hang", () => diff_test_request())) catch {
        DiffFailure(message) => assert_true(message.contains("timed out"))
        err => raise err
      } noraise {
        _ => fail("hung pooled worker succeeded")
      }
      assert_eq(executor.idle_workers.length(), 0)
    })
  })
}
