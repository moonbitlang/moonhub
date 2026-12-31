///|
priv struct ReleaseWriter {
  controller : @io.BinaryWriterController
  mut written : Int32
  stall : Bool
  disconnected : Bool
}

///|
impl @io.BinaryWriter for ReleaseWriter

///|
impl @io.BinaryWriterImpl for ReleaseWriter with fn name(_) {
  "ReleaseWriter"
}

///|
impl @io.BinaryWriterImpl for ReleaseWriter with fn get_controller(self) {
  self.controller
}

///|
impl @io.BinaryWriterImpl for ReleaseWriter with fn flush_partial_data(_) {
  ()
}

///|
impl @io.BinaryWriterImpl for ReleaseWriter with fn raw_write_impl(
  self,
  _data,
  offset~,
  len~,
) {
  ignore(offset)
  if self.stall {
    @async.Semaphore(1, initial_value=0).acquire()
  }
  if self.disconnected {
    raise Failure::Failure("peer disconnected")
  }
  self.written += len
  len
}

///|
async test "release downloads bound read and write stalls and release permits on every failure" {
  let transfers = @async.Semaphore(1)
  for failure in ["read", "write", "disconnect", "revoked"] {
    let writer : ReleaseWriter = {
      controller: @io.BinaryWriterController(),
      written: 0,
      stall: failure == "write",
      disconnected: failure == "disconnect",
    }
    let mut read_count = 0
    try
      with_release_transfer(transfers, () => {
        stream_artifact(
          () => {
            if failure == "read" {
              @async.Semaphore(1, initial_value=0).acquire()
            }
            read_count += 1
            if read_count <= 2 {
              Some(b"x")
            } else {
              None
            }
          },
          writer,
          () => {
            if failure == "revoked" && read_count == 2 {
              raise @domain.Forbidden(message="revoked")
            }
          },
          read_timeout_ms=15,
          timeout_ms=15,
        )
      })
    catch {
      @async.TimeoutError =>
        assert_true(failure == "read" || failure == "write")
      @domain.Forbidden(_) => assert_eq(failure, "revoked")
      @io.WriterError::TransportError(Failure::Failure("peer disconnected"), ..) =>
        assert_eq(failure, "disconnect")
      err => raise err
    } noraise {
      _ => fail(failure)
    }
    assert_eq(writer.written, if failure == "revoked" { 1 } else { 0 })
    assert_true(transfers.try_acquire())
    transfers.release()
  }
  transfers.acquire()
  try
    with_release_transfer(
      transfers,
      () => fail("queue limit bypassed"),
      timeout_ms=15,
    )
  catch {
    @domain.ServiceUnavailable(_) => ()
    err => raise err
  } noraise {
    _ => fail("unbounded wait")
  }
  assert_false(transfers.try_acquire())
  transfers.release()
}

///|
async test "with_semaphore_timeout does not leak permits when cancel races with release" {
  let sem = @async.Semaphore(1)
  for _ in 0..<25 {
    sem.acquire()
    let entered = Ref(false)
    @async.with_task_group(group => {
      let started = @async.Semaphore(1, initial_value=0)
      let waiter = group.spawn(() => {
        started.release()
        with_semaphore_timeout(
          sem,
          5000,
          () => entered.val = true,
          timeout_error=@domain.ServiceUnavailable(message="busy"),
        ) catch {
          _ => ()
        }
      })
      started.acquire()
      @async.sleep(1)
      // Grant the permit before the cancelled waiter resumes. It must release
      // the permit without starting the transfer.
      waiter.cancel()
      sem.release()
    })
    assert_false(entered.val)
    assert_true(sem.try_acquire())
    sem.release()
  }
}
