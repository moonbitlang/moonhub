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
async fn with_release_transfer(
  transfers : @async.Semaphore,
  send : async () -> Unit,
  timeout_ms~ : Int32 = 30000,
) -> Unit {
  @async.with_timeout(timeout_ms, () => transfers.acquire())
  defer transfers.release()
  send()
}
