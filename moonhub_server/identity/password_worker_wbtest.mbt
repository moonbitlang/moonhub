///|
let bcrypt_worker_bin : String = "../_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe"

///|
test "parse_bcrypt_worker_limit clamps configured bounds" {
  assert_eq(parse_bcrypt_worker_limit(None, 4, 1, 16), 4)
  assert_eq(parse_bcrypt_worker_limit(Some(""), 4, 1, 16), 4)
  assert_eq(parse_bcrypt_worker_limit(Some("abc"), 4, 1, 16), 4)
  assert_eq(parse_bcrypt_worker_limit(Some("0"), 4, 1, 16), 1)
  assert_eq(parse_bcrypt_worker_limit(Some("-5"), 4, 1, 16), 1)
  assert_eq(parse_bcrypt_worker_limit(Some("8"), 4, 1, 16), 8)
  assert_eq(parse_bcrypt_worker_limit(Some("64"), 4, 1, 16), 16)
}

///|
async test "isolated bcrypt worker pool keeps event loop responsive, reuses workers, and handles overload and cancellation" {
  @async.with_task_group(group => {
    let pool = PasswordWorkerPool::new(
      bcrypt_worker_bin,
      group,
      workers=2,
      max_pending=4,
    )
    defer pool.close()

    // 1. Run two concurrent cost-12 bcrypt hashes while ticking an unrelated
    // 10ms timer on the event loop; the timer must make steady progress.
    let mut ticks = 0
    let mut hashing = true
    let ticker = group.spawn(() => {
      while hashing {
        @async.sleep(10)
        ticks += 1
      }
    })
    let first_task = group.spawn(() => pool.hash_password("FirstSecret123!"))
    let second_task = group.spawn(() => pool.hash_password("SecondSecret456!"))
    let first_hash = first_task.wait()
    let second_hash = second_task.wait()
    hashing = false
    ticker.wait()

    assert_true(first_hash.has_prefix("$2b$12$"))
    assert_true(second_hash.has_prefix("$2b$12$"))
    assert_true(
      ticks >= 3,
      msg="event loop stalled during bcrypt (ticks=\{ticks})",
    )

    // 2. Verify matches existing hashes and reuses persistent workers.
    assert_true(pool.verify_password("FirstSecret123!", first_hash))
    assert_false(pool.verify_password("WrongPassword!", first_hash))
    assert_true(pool.verify_password("SecondSecret456!", second_hash))
    assert_true(pool.worker_reuses > 0L, msg="expected persistent worker reuse")

    // 3. Overload protection: bounded max_pending rejects excess concurrent work.
    let tight = PasswordWorkerPool::new(
      bcrypt_worker_bin,
      group,
      workers=1,
      max_pending=1,
    )
    defer tight.close()
    let inflight = group.spawn(() => tight.hash_password("BusySecret789!"))
    @async.sleep(20)
    try ignore(tight.hash_password("OverloadedSecret000!")) catch {
      @domain.ServiceUnavailable(_) => ()
      err => raise err
    } noraise {
      _ => fail("expected ServiceUnavailable when bcrypt queue is saturated")
    }
    let busy_hash = inflight.wait()
    assert_true(tight.verify_password("BusySecret789!", busy_hash))

    // 4. Cancellation safety: cancelling an in-flight bcrypt call kills that
    // worker cleanly and subsequent calls succeed on a fresh worker.
    let victim = group.spawn(() => tight.hash_password("CancelledSecret111!"))
    @async.sleep(20)
    victim.cancel()
    ignore(victim.wait()) catch {
      _ => ()
    }
    assert_true(tight.verify_password("FirstSecret123!", first_hash))
  })
}
