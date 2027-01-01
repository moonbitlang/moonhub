///|
test "parse_worker_count clamps configured webhook worker bounds" {
  assert_eq(parse_worker_count(None, 4, 1, 16), 4)
  assert_eq(parse_worker_count(Some(""), 4, 1, 16), 4)
  assert_eq(parse_worker_count(Some("invalid"), 4, 1, 16), 4)
  assert_eq(parse_worker_count(Some("0"), 4, 1, 16), 1)
  assert_eq(parse_worker_count(Some("-2"), 4, 1, 16), 1)
  assert_eq(parse_worker_count(Some("6"), 4, 1, 16), 6)
  assert_eq(parse_worker_count(Some("99"), 4, 1, 16), 16)
}

///|
async test "stalled webhook destination does not block unrelated destination delivery" {
  @test_support.with_repository_test_data((pool, root) => {
    @async.with_task_group(group => {
      let slow_server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer slow_server.close()
      let fast_server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer fast_server.close()
      let slow_origin = "http://127.0.0.1:\{slow_server.addr.port()}"
      let fast_origin = "http://127.0.0.1:\{fast_server.addr.port()}"
      let policy = Policy::new(allowed_origins=[slow_origin, fast_origin])
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let slow_hook = save_hook(
        pool,
        actor,
        repo,
        0L,
        0L,
        slow_origin + "/slow",
        "0123456789abcdef",
        [Push],
        true,
        policy,
      )
      let fast_hook = save_hook(
        pool,
        actor,
        repo,
        0L,
        0L,
        fast_origin + "/fast",
        "fedcba9876543210",
        [Push],
        true,
        policy,
      )
      let mut slow_entered = false
      let mut fast_received = false
      let release_slow = @async.CondVar::Cond()
      let mut allow_slow_finish = false
      group.spawn_bg(no_wait=true, () => {
        slow_server.run_forever((_req, body, conn) => {
          ignore(body.read_all())
          slow_entered = true
          while !allow_slow_finish {
            release_slow.wait()
          }
          conn.send_response(204, "No Content", extra_headers={
            "Content-Length": "0",
          })
          conn.end_response()
        })
      })
      group.spawn_bg(no_wait=true, () => {
        fast_server.run_forever((_req, body, conn) => {
          ignore(body.read_all())
          fast_received = true
          conn.send_response(204, "No Content", extra_headers={
            "Content-Length": "0",
          })
          conn.end_response()
        })
      })
      // Enqueue slow destination first, then fast destination.
      ping(pool, actor, repo, slow_hook)
      ping(pool, actor, repo, fast_hook)
      @async.with_timeout(8000, () => {
        @async.with_task_group(workers => {
          start_worker(pool, root, policy, workers, workers=2)
          while !slow_entered || !fast_received {
            @async.sleep(20)
          }
          // Wait until fast_hook is marked succeeded while slow_hook is still stalled.
          while deliveries(pool, actor, repo, fast_hook)[0].status !=
                "succeeded" {
            @async.sleep(20)
          }
          assert_eq(
            deliveries(pool, actor, repo, slow_hook)[0].status,
            "sending",
          )
          allow_slow_finish = true
          release_slow.broadcast()
          while deliveries(pool, actor, repo, slow_hook)[0].status !=
                "succeeded" {
            @async.sleep(20)
          }
          workers.return_immediately(())
        })
      })
      assert_eq(deliveries(pool, actor, repo, fast_hook)[0].status, "succeeded")
      assert_eq(deliveries(pool, actor, repo, slow_hook)[0].status, "succeeded")
    })
  })
}

///|
async test "cancelling webhook workers aborts stalled delivery promptly" {
  @test_support.with_repository_test_data((pool, root) => {
    @async.with_task_group(group => {
      let slow_server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer slow_server.close()
      let slow_origin = "http://127.0.0.1:\{slow_server.addr.port()}"
      let policy = Policy::new(allowed_origins=[slow_origin])
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let slow_hook = save_hook(
        pool,
        actor,
        repo,
        0L,
        0L,
        slow_origin + "/stall",
        "0123456789abcdef",
        [Push],
        true,
        policy,
      )
      let mut slow_entered = false
      let hold = @async.CondVar::Cond()
      group.spawn_bg(no_wait=true, () => {
        slow_server.run_forever((_req, body, _conn) => {
          ignore(body.read_all())
          slow_entered = true
          hold.wait()
        })
      })
      ping(pool, actor, repo, slow_hook)
      @async.with_timeout(3000, () => {
        @async.with_task_group(workers => {
          start_worker(pool, root, policy, workers, workers=2)
          while !slow_entered {
            @async.sleep(20)
          }
          workers.return_immediately(())
        })
      })
      // Delivery remains in sending state for lease-expiry redelivery.
      assert_eq(deliveries(pool, actor, repo, slow_hook)[0].status, "sending")
    })
  })
}
