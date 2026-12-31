///|
priv enum BridgeRequest {
  Verify
  Read(ReadObject)
  Put(PutObject)
  Compose(ComposeObject)
  Remove(ObjectKey)
}

///|
impl ToJson for BridgeRequest with fn to_json(self) {
  match self {
    Verify => {}
    Read(v) => ToJson::to_json(v)
    Put(v) => ToJson::to_json(v)
    Compose(v) => ToJson::to_json(v)
    Remove(v) => ToJson::to_json(v)
  }
}

///|
#derive(ToJson)
priv struct BridgeHeader {
  version : Int32
  operation : String
  location : Location
  request : BridgeRequest
}

///|
#derive(FromJson)
priv struct BridgeResponse {
  version : Int32?
  size : String?
  digest : String?
}

///|
#derive(FromJson)
priv struct ReadResponse {
  ok : Bool
}

///|
#derive(ToJson)
priv struct ReadObject {
  key : String
  size : String
}

///|
async fn Store::s3_exchange(
  self : Store,
  operation : String,
  request : BridgeRequest,
  bytes : Bytes,
  consume : async (@process.ReadFromProcess) -> Json,
) -> Json {
  @async.with_timeout(600000, () => {
    let helper = if self.helper == "moonhub_server/storage/s3/bridge.mjs" &&
      !@fs.exists(self.helper) &&
      @fs.exists("storage/s3/bridge.mjs") {
      // Moon module tests launch from moonhub_server, while the service and
      // production image launch from the repository/application root.
      "storage/s3/bridge.mjs"
    } else {
      self.helper
    }
    let mut result = Json::null()
    @async.with_task_group(group => {
      let child = @process.spawn(
        group,
        self.node,
        [helper],
        stdin=FeedFromParent,
        stdout=Collect,
        stderr=Collect,
        cancel_handler=@process.graceful_cancel(timeout=5000),
      )
      let writer = child.stdin
      group.add_defer(() => writer.close())
      let reader = child.stdout
      group.add_defer(() => reader.close())
      let errors = child.stderr
      group.add_defer(() => errors.close())
      group.spawn_bg(() => {
        defer writer.close()
        let header : BridgeHeader = {
          version: 1,
          operation,
          location: self.descriptor,
          request,
        }
        writer.text.write(ToJson::to_json(header).stringify() + "\n")
        writer.write(bytes)
      })
      // SDK diagnostics can contain endpoints/credentials. Never reflect them in
      // HTTP errors or retain unbounded subprocess output.
      group.spawn_bg(() => {
        while errors.read() is Some(_) {

        }
      })
      result = consume(reader)
      guard child.wait() == 0 else { raise Unavailable }
    })
    result
  })
}

///|
async fn Store::s3_command(
  self : Store,
  operation : String,
  request : BridgeRequest,
  bytes : Bytes,
) -> BridgeResponse {
  let result = self.s3_exchange(operation, request, bytes, reader => {
    let output : Array[Byte] = []
    while reader.read() is Some(chunk) {
      guard output.length() + chunk.length() <= 65536 else { raise Unavailable }
      output.append(chunk.to_array())
    }
    guard !output.is_empty() else { raise Unavailable }
    @json.parse(@utf8.decode(Bytes::from_array(output)))
  })
  @json.from_json(result) catch {
    _ => raise Unavailable
  }
}

///|
async fn Store::s3_stream(
  self : Store,
  key : String,
  size : Int64,
  consume : async (Reader) -> Unit,
) -> Unit {
  ignore(
    self.s3_exchange(
      "read",
      Read(ReadObject::{ key, size: size.to_string(), }),
      b"",
      reader => {
        let header = reader.text.read_until("\n").unwrap_or("")
        guard !header.is_empty() &&
          header.length() <= 4096 &&
          (@json.from_json(@json.parse(header)) : ReadResponse).ok else {
          raise Unavailable
        }
        let stream = Reader(reader, size, timeout_ms=30000)
        consume(stream)
        guard stream.remaining == 0L else { raise IntegrityFailure }
        Json::null()
      },
    ),
  )
}
