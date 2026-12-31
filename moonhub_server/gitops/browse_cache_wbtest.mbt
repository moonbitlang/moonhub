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
          let pid = @fs.read_text(pid_path).trim().to_owned()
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
      let code = @process.run(
          "kill",
          ["-0", pid],
          stdout=Collect,
          stderr=Collect,
        ).exit_code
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

///|
async test "browse refs cache serves warm revisions without front_slots and invalidates immediately on ref mutations" {
  @test_support.with_git_test_repo((_, dir) => {
    let browser = TreeHistory::new()
    let initial = browser.revision(dir, None)
    assert_eq(initial.rev, "master")
    assert_eq(browser.browse_refs_key.length(), 1)
    let first_fp = browser.browse_refs_key[dir]
    let bytes_after_first = browser.cache_bytes

    // Exhaust all 4 front_slots: a warm revision hit must succeed without acquiring slots or spawning git.
    for _ in 0..<4 {
      assert_true(browser.front_slots.try_acquire())
    }
    defer (for _ in 0..<4 {
      browser.front_slots.release()
    })
    let warm = browser.revision(dir, None)
    assert_eq(warm.rev, initial.rev)
    assert_eq(warm.sha, initial.sha)
    assert_eq(browser.browse_refs_key[dir], first_fp)

    // Release slots, mutate refs (new branch + packed-refs + HEAD change), and confirm immediate refresh & single-entry replacement.
    for _ in 0..<4 {
      browser.front_slots.release()
    }
    let sha = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    ignore(run_git(dir, ["update-ref", "refs/heads/feature/cache", sha]))
    ignore(run_git(dir, ["pack-refs", "--all"]))
    ignore(run_git(dir, ["symbolic-ref", "HEAD", "refs/heads/feature/cache"]))
    let updated = browser.revision(dir, None)
    assert_eq(updated.rev, "feature/cache")
    assert_eq(updated.sha, Some(sha))
    assert_true(browser.browse_refs_key[dir] != first_fp)
    assert_eq(browser.cache.length(), 1)
    assert_true(browser.cache_bytes >= bytes_after_first)

    // Lock file present bypasses fingerprinting cleanly.
    @fs.write_text(dir + "/packed-refs.lock", "", create_mode=CreateOrTruncate)
    defer @fs.remove(dir + "/packed-refs.lock", allow_missing=true)
    assert_eq(browse_refs_fingerprint(dir), None)

    // Re-acquire slots so defer balances cleanly.
    for _ in 0..<4 {
      assert_true(browser.front_slots.try_acquire())
    }
  })
}

///|
async test "browse refs fingerprint bails out immediately when loose refs exceed budget" {
  @test_support.with_git_test_repo((_, dir) => {
    let sha = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    let refs = StringBuilder()
    for i in 0..<4100 {
      refs.write_string("create refs/heads/many/\{i} \{sha}\n")
    }
    ignore(merge_git(dir, ["update-ref", "--stdin"], input=refs.to_string()))
    let started = @async.now()
    assert_eq(browse_refs_fingerprint(dir), None)
    assert_true(@async.now() - started < 1000L)
  })
}

///|
async test "download_revision resolves exact commit SHA without loading browse refs" {
  @test_support.with_git_test_repo((_, dir) => {
    let sha = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    let browser = TreeHistory::new()
    let (resolved_sha, resolved_path) = browser.download_revision(
      dir, sha, "README.md",
    )
    assert_eq(resolved_sha, sha)
    assert_eq(resolved_path, "README.md")
    // Full SHA download bypassed load_browse_refs entirely.
    assert_eq(browser.browse_refs_key.length(), 0)

    // Named branch downloads still resolve via browse refs.
    let (branch_sha, branch_path) = browser.download_revision(
      dir, "master", "README.md",
    )
    assert_eq(branch_sha, sha)
    assert_eq(branch_path, "README.md")
    assert_eq(browser.browse_refs_key.length(), 1)
  })
}

///|
async test "browse refs fingerprint uses O(1) stat metadata for large packed-refs" {
  @test_support.with_git_test_repo((_, dir) => {
    let sha = run_git(dir, ["rev-parse", "master"]).trim().to_owned()
    let updates = StringBuilder()
    for i in 0..<3500 {
      updates.write_string(
        "create refs/moonhub/archive/large-packed-ref-\{i} \{sha}\n",
      )
    }
    ignore(merge_git(dir, ["update-ref", "--stdin"], input=updates.to_string()))
    ignore(run_git(dir, ["pack-refs", "--all"]))
    assert_true(@fs.file_size(dir + "/packed-refs") > 262144L)
    let first = browse_refs_fingerprint(dir)
    assert_true(first is Some(_))
    ignore(run_git(dir, ["update-ref", "refs/heads/after-pack", sha]))
    ignore(run_git(dir, ["pack-refs", "--all"]))
    let second = browse_refs_fingerprint(dir)
    assert_true(second is Some(_))
    assert_true(first != second)
  })
}
