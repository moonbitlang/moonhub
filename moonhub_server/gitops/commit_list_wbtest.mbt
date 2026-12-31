///|
async test "commit list drains long UTF-8 fields and keeps raw history separate" {
  @test_support.with_git_test_repo((_, dir) => {
    let root = branch_sha(dir, "master")
    let tree = merge_git(dir, ["rev-parse", "master^{tree}"]).trim().to_owned()
    let name = "n".repeat(511)
    let email = "e".repeat(511) + "🌙@example.invalid"
    let identity : GitIdentity = { name: name + "🌙", email, }
    let subject = "s".repeat(2047)
    let first = create_commit(
      dir,
      tree~,
      parents=[root],
      message=subject + "🌙".repeat(3000),
      author=identity,
      committer=identity,
      failure_message="fixture",
    )
    let second = create_commit(
      dir,
      tree~,
      parents=[first],
      message="second",
      author={ name: "Same", email, },
      committer={ name: "Same", email: email + "2", },
      failure_message="fixture",
    )
    ignore(run_git(dir, ["replace", second, root]))
    assert_eq(list_commits(dir, second).length(), 1)
    let rows = TreeHistory::new().list_commits(dir, second)
    assert_eq(rows.map(row => row.hash), [second, first, root])
    assert_eq(rows[0].subject, "second")
    assert_eq(rows[0].committer, Some("Same"))
    assert_eq(rows[1].subject, subject + "…")
    assert_eq(rows[1].author, name + "…")
    assert_eq(rows[1].committer, Some(name + "…"))
    assert_true(rows[2].committer is None)
  })
}

///|
async test "commit list caches immutable commit SHAs without acquiring front_slots on warm hits" {
  @test_support.with_git_test_repo((_, dir) => {
    let sha = branch_sha(dir, "master")
    let history = TreeHistory::new()
    let first = history.list_commits(dir, sha)
    assert_eq(first.length(), 1)
    assert_eq(first[0].hash, sha)

    // Exhaust all 4 front_slots: a cached commit SHA hit must succeed without spawning git.
    for _ in 0..<4 {
      assert_true(history.front_slots.try_acquire())
    }
    defer (for _ in 0..<4 {
      history.front_slots.release()
    })
    let warm = history.list_commits(dir, sha)
    assert_eq(warm.length(), 1)
    assert_eq(warm[0].hash, sha)
  })
}

///|
async test "commit list counts every byte including the final NUL" {
  @test_support.with_git_test_repo((_, dir) => {
    let tree = merge_git(dir, ["rev-parse", "master^{tree}"]).trim().to_owned()
    let who : GitIdentity = { name: "n", email: "e", }
    let history = TreeHistory::new()
    // SHA, four one-byte identity fields, short author date and seven NULs.
    let size = 2097152 - tree.length() - 4 - 10 - 7
    for extra in 0..<2 {
      let sha = create_commit(
        dir,
        tree~,
        parents=[],
        message="x".repeat(size + extra),
        author=who,
        committer=who,
        failure_message="fixture",
      )
      if extra == 0 {
        assert_eq(
          history.list_commits(dir, sha)[0].subject,
          "x".repeat(2048) + "…",
        )
      } else {
        try {
          ignore(history.list_commits(dir, sha))
          fail("accepted oversized output")
        } catch {
          InternalFailure(details~) =>
            assert_eq(details, "Git commit list exceeds output limit")
          err => raise err
        }
      }
    }
    assert_eq(history.list_commits(dir, "master").length(), 1)
  })
}

///|
async test "commit list timeout and cancellation reap the worker and return foreground permits" {
  if @async.platform is Windows {
    return
  }
  @test_support.with_git_test_repo((root, dir) => {
    let history = TreeHistory::new()
    for mode in ["cancel", "timeout"] {
      let script = root + "/" + mode
      let pid_file = script + ".pid"
      write_cpu_worker_fixture(script, pid_file)
      @async.with_task_group(group => {
        let worker = group.spawn(() => {
          try {
            ignore(history.read_commit_list(script, []))
            fail("unexpected completion")
          } catch {
            @async.TimeoutError => assert_eq(mode, "timeout")
            err => raise err
          }
        })
        let pid = await_worker_pid(pid_file)
        for _ in 0..<3 {
          assert_true(history.front_slots.try_acquire())
        }
        assert_false(history.front_slots.try_acquire())
        if mode == "cancel" {
          worker.cancel()
        }
        worker.wait() catch {
          @async.WaitedTaskAlreadyCancelled => assert_eq(mode, "cancel")
          err => raise err
        }
        let code = @process.run(
            "kill",
            ["-0", pid],
            stdout=Collect,
            stderr=Collect,
          ).exit_code
        assert_true(code != 0)
        assert_true(history.front_slots.try_acquire())
        for _ in 0..<4 {
          history.front_slots.release()
        }
        assert_eq(history.list_commits(dir, "master").length(), 1)
      })
    }
  })
}
