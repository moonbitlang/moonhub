///|
// The file and constructor stay private: ownership passes to the factory and
// callers can only release the resulting handle, never relock its file.
struct FileLock {
  file : @fs.File
  mut held : Bool
  mut closed : Bool
}

///|
const INITIAL_POLL_MS : Int32 = 1

///|
const MAX_POLL_MS : Int32 = 10

///|
/// Take ownership of an open file and wait for its lock. On failure, timeout or
/// cancellation, release any acquired lock and close the file. The caller must
/// not use the file after passing it here, including through aliases.
pub async fn acquire(
  file : @fs.File,
  mode~ : @fs.Lock = Exclusive,
  timeout_ms? : Int32,
) -> FileLock {
  let lock = { file, held: false, closed: false, }
  errdefer lock.close()
  // Respect an already-cancelled task before taking the lock.
  if @async.is_being_cancelled() {
    @async.pause()
  }
  // Poll non-blocking try_lock instead of cancelling a blocking worker-thread
  // flock(): the pinned native runtime's `moonbit_rt_cancel_worker` writes
  // `Cancelling` non-atomically over a concurrent worker transition to
  // `Waiting`, which drops the completion event and hangs Linux `sigwait`.
  // Polling also avoids pinning worker threads during contended waits.
  async fn take_lock() -> Unit {
    for delay_ms = INITIAL_POLL_MS {
      if file.try_lock(mode) {
        // Record ownership before leaving with_timeout: its scope may still
        // raise after this callback succeeds, in which case errdefer must also
        // unlock.
        lock.held = true
        return
      }
      @async.sleep(delay_ms)
      let next_delay = delay_ms * 2
      continue if next_delay < MAX_POLL_MS { next_delay } else { MAX_POLL_MS }
    }
  }
  match timeout_ms {
    Some(ms) => @async.with_timeout(ms, take_lock)
    None => take_lock()
  }
  lock
}

///|
/// Take ownership of an open file and try to lock it immediately. Contention
/// closes the file and returns None; other errors close it and propagate.
/// The caller must not use the file after passing it here.
pub fn try_acquire(
  file : @fs.File,
  mode~ : @fs.Lock = Exclusive,
) -> FileLock? raise {
  errdefer file.close()
  if file.try_lock(mode) {
    Some({ file, held: true, closed: false, })
  } else {
    file.close()
    None
  }
}

///|
/// Release the lock before closing its file, even if a child process or dup()
/// retains the same open file description. Repeated closes, including through
/// aliases, are harmless.
pub fn FileLock::close(self : FileLock) -> Unit {
  if self.closed {
    return
  }
  self.closed = true
  defer self.file.close()
  if self.held {
    self.file.unlock()
  }
}
