///|
pub async fn download_release_asset(
  res : @moonback.Responder,
  service : @releases.Service,
  access : @releases.Access,
  id : Int64,
  transfers : @async.Semaphore,
  cache_control~ : String,
) -> Unit {
  @async.with_timeout(30000, () => transfers.acquire())
  defer transfers.release()
  service.download(access, id, (asset, reader, authorize) => {
    let writer = res.respond(headers={
      "Content-Type": "application/octet-stream",
      "Content-Length": asset.size.to_string(),
      "Content-Disposition": attachment_disposition(asset.name, inline=false),
      "X-Content-Type-Options": "nosniff",
      "Cache-Control": cache_control,
    })
    while @async.with_timeout(30000, () => reader.read()) is Some(bytes) {
      authorize()
      @async.with_timeout(30000, () => writer.write(bytes))
    }
  })
}
