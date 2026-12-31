///|
pub async fn stream_artifact(
  read : async () -> Bytes?,
  writer : &@io.BinaryWriter,
  authorize : async () -> Unit,
  read_timeout_ms? : Int32,
  timeout_ms~ : Int32 = 30000,
) -> Unit {
  for ;; {
    let result = match read_timeout_ms {
      Some(timeout) => @async.with_timeout(timeout, read)
      None => read()
    }
    guard result is Some(chunk) else { break }
    authorize()
    @async.with_timeout(timeout_ms, () => writer.write(chunk))
  }
}
