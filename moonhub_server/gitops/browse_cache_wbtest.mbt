///|
async test "browse query shares results and one cancelled caller leaves the worker running" {
  let browser = TreeHistory::new()
  let started = @async.Semaphore(1, initial_value=0)
  let finish = @async.Semaphore(1, initial_value=0)
  let key = Count(@domain.RepositoryId::new(1L), "commit")
  @async.with_task_group(group => {
    let first = group.spawn(() => {
      browser.browse_query(key, deferred=true, () => {
        started.release()
        finish.acquire()
        CommitCount(12L)
      })
    })
    started.acquire()
    let second = group.spawn(() => {
      browser.browse_query(key, deferred=true, () => {
        fail("second caller started a duplicate query")
      })
    })
    @async.with_timeout(1000, () => {
      while browser.inflight[key].0.waiters < 2 {
        @async.sleep(0)
      }
    })
    first.cancel()
    ignore(first.wait()) catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
    assert_true(
      browser.cached_count(@domain.RepositoryId::new(1L), "commit") is None,
    )
    finish.release()
    assert_true(second.wait() is CommitCount(12L))
  })
  assert_eq(
    browser.cached_count(@domain.RepositoryId::new(1L), "commit"),
    Some(12L),
  )
  assert_true(
    browser.cached_count(@domain.RepositoryId::new(2L), "commit") is None,
  )
  assert_true(browser.inflight.is_empty())
}

///|
async test "last browse waiter cancels and reaps the subprocess before returning" {
  if @async.platform is Windows {
    return
  }
  @test_support.with_git_test_repo((root, _) => {
    let pid_path = root + "/process-id"
    let script = root + "/wait"
    write_cpu_worker_fixture(script, pid_path)
    let browser = TreeHistory::new()
    let key = Count(@domain.RepositoryId::new(1L), "retry")
    @async.with_task_group(group => {
      let waiter = group.spawn(() => {
        browser.browse_query(key, deferred=true, () => {
          ignore(bounded_process(script, [], "", 16))
          CommitCount(1L)
        })
      })
      let pid = @async.with_timeout(15000, () => {
        while !@fs.exists(pid_path) {
          @async.sleep(10)
        }
        for ;; {
          let pid = @fs.read_file(pid_path).text().trim().to_owned()
          if !pid.is_empty() {
            return pid
          }
          @async.sleep(10)
        }
      })
      for _ in 0..<3 {
        assert_true(browser.slots.try_acquire())
      }
      assert_false(browser.slots.try_acquire())
      for _ in 0..<4 {
        assert_true(browser.front_slots.try_acquire())
      }
      assert_false(browser.front_slots.try_acquire())
      for _ in 0..<4 {
        browser.front_slots.release()
      }
      waiter.cancel()
      ignore(waiter.wait()) catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      }
      let (code, _, _) = @process.collect_output("kill", ["-0", pid])
      assert_true(code != 0)
      assert_true(browser.slots.try_acquire())
      for _ in 0..<4 {
        browser.slots.release()
      }
      assert_true(browser.inflight.is_empty())
      assert_true(
        browser.cached_count(@domain.RepositoryId::new(1L), "retry") is None,
      )
      let value = browser.browse_query(key, deferred=true, () => CommitCount(2L))
      assert_true(value is CommitCount(2L))
    })
  })
}

///|
async test "browse cache evicts across query kinds within one 32 MiB budget" {
  let browser = TreeHistory::new()
  browser.remember(Count(@domain.RepositoryId::new(1L), "old"), CommitCount(1L))
  browser.remember(
    FileIndex(@domain.RepositoryId::new(1L), "old"),
    Files(["old.txt"], false),
  )
  let preview = Text(Some("x".repeat(131072)))
  for index in 0..<140 {
    browser.remember(
      Preview(@domain.RepositoryId::new(1L), index.to_string(), 262144, None),
      preview,
    )
    assert_true(browser.cache_bytes <= browse_cache_limit)
  }
  assert_true(browser.cache_bytes > 30 * 1024 * 1024)
  assert_true(
    browser.cached(Count(@domain.RepositoryId::new(1L), "old")) is None,
  )
  assert_true(
    browser.cached(FileIndex(@domain.RepositoryId::new(1L), "old")) is None,
  )
  assert_true(
    browser.cached(Preview(@domain.RepositoryId::new(1L), "139", 262144, None))
    is Some(_),
  )
}
