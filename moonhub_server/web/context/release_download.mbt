///|
pub async fn download_release_asset(
  res : @moonback.Responder,
  service : @releases.Service,
  access : @releases.Access,
  id : Int64,
  transfers : @async.Semaphore,
  cache_control~ : String,
) -> Unit {
  with_release_transfer(transfers, () => {
    service.download(access, id, (asset, reader, authorize) => {
      let writer = res.respond(headers={
        "Content-Type": "application/octet-stream",
        "Content-Length": asset.size.to_string(),
        "Content-Disposition": attachment_disposition(asset.name, inline=false),
        "X-Content-Type-Options": "nosniff",
        "Cache-Control": cache_control,
      })
      stream_artifact(
        () => reader.read(),
        writer,
        authorize,
        read_timeout_ms=30000,
      )
    })
  })
}

///|
/// Acquire a semaphore permit with a timeout without leaking on cancel/release races.
pub async fn[T] with_semaphore_timeout(
  sem : @async.Semaphore,
  timeout_ms : Int32,
  f : async () -> T,
  timeout_error? : Error,
) -> T {
  let mut acquired = false
  defer (if acquired { sem.release() })
  @async.with_timeout(
    timeout_ms,
    () => {
      sem.acquire()
      // A simultaneous release can grant a cancelled waiter the permit.
      // Record ownership before propagating cancellation out of with_timeout.
      acquired = true
      if @async.is_being_cancelled() {
        @async.pause()
      }
    },
    error?=timeout_error,
  )
  f()
}

///|
async fn with_release_transfer(
  transfers : @async.Semaphore,
  send : async () -> Unit,
  timeout_ms~ : Int32 = 30000,
) -> Unit {
  with_semaphore_timeout(
    transfers,
    timeout_ms,
    send,
    timeout_error=@domain.ServiceUnavailable(
      message="Release downloads are temporarily busy. Please try again shortly.",
    ),
  )
}
