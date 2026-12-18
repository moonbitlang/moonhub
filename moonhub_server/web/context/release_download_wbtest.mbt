///|
priv struct ReleaseWriter {
  mut written : Int32
  stall : Bool
  disconnected : Bool
}

///|
impl @io.Writer for ReleaseWriter with fn write_once(self, _data, offset~, len~) {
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
      Failure::Failure("peer disconnected") => assert_eq(failure, "disconnect")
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
    @async.TimeoutError => ()
    err => raise err
  } noraise {
    _ => fail("unbounded wait")
  }
  assert_false(transfers.try_acquire())
  transfers.release()
}
