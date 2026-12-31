///|
priv enum BridgeRequest {
  Verify
  Read(ReadObject)
  ReadRange(ReadRangeObject)
  Put(PutObject)
  PutCas(PutCasObject)
  Compose(ComposeObject)
  Remove(ObjectKey)
  Head(ObjectKey)
  PresignPut(PresignPutObject)
  PresignGet(PresignGetObject)
}

///|
impl ToJson for BridgeRequest with fn to_json(self) {
  match self {
    Verify => {}
    Read(v) => ToJson::to_json(v)
    ReadRange(v) => ToJson::to_json(v)
    Put(v) => ToJson::to_json(v)
    PutCas(v) => ToJson::to_json(v)
    Compose(v) => ToJson::to_json(v)
    Remove(v) => ToJson::to_json(v)
    Head(v) => ToJson::to_json(v)
    PresignPut(v) => ToJson::to_json(v)
    PresignGet(v) => ToJson::to_json(v)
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
  exists : Bool?
  sha256 : String?
  url : String?
  headers : Map[String, String]?
  expires_in : Int32?
}

///|
#derive(ToJson)
priv struct PutCasObject {
  key : String
  size : Int32
  sha256 : String
}

///|
#derive(ToJson)
priv struct PresignPutObject {
  key : String
  size : String
  sha256 : String
  expires_in : Int32
}

///|
#derive(ToJson)
priv struct PresignGetObject {
  key : String
  expires_in : Int32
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
#derive(ToJson)
priv struct ReadRangeObject {
  key : String
  offset : String
  length : Int32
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
    let (stdin, writer) = @process.write_to_process()
    defer writer.close()
    let (reader, stdout) = @process.read_from_process()
    defer reader.close()
    let (errors, stderr) = @process.read_from_process()
    defer errors.close()
    @async.with_task_group(group => {
      let child = @process.spawn(
        group,
        self.node,
        [helper],
        stdin~,
        stdout~,
        stderr~,
        cancel_handler=@process.graceful_cancel(timeout=5000),
      )
      group.spawn_bg(() => {
        defer writer.close()
        let header : BridgeHeader = {
          version: 1,
          operation,
          location: self.descriptor,
          request,
        }
        writer.write(ToJson::to_json(header).stringify() + "\n")
        writer.write(bytes)
      })
      // SDK diagnostics can contain endpoints/credentials. Never reflect them in
      // HTTP errors or retain unbounded subprocess output.
      group.spawn_bg(() => {
        while errors.read_some(max_len=4096) is Some(_) {

        }
      })
      let result = consume(reader)
      guard child.wait() == 0 else { raise Unavailable }
      result
    })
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
    while reader.read_some(max_len=4096) is Some(chunk) {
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
        let header = reader.read_until("\n").unwrap_or("")
        guard !header.is_empty() &&
          header.length() <= 4096 &&
          (@json.from_json(@json.parse(header)) : ReadResponse).ok else {
          raise Unavailable
        }
        let mut remaining = size
        consume({
          next: () => {
            let chunk = @async.with_timeout(30000, () => {
              reader.read_some(max_len=65536)
            })
            if chunk is Some(bytes) {
              remaining -= bytes.length().to_int64()
            }
            guard remaining >= 0L && (chunk is Some(_) || remaining == 0L) else {
              raise IntegrityFailure
            }
            chunk
          },
        })
        guard remaining == 0L else { raise IntegrityFailure }
        Json::null()
      },
    ),
  )
}

///|
async fn Store::s3_read_range(
  self : Store,
  key : String,
  offset : Int64,
  length : Int32,
) -> Bytes {
  let out = Buffer(capacity=length)
  ignore(
    self.s3_exchange(
      "read_range",
      ReadRange(ReadRangeObject::{ key, offset: offset.to_string(), length, }),
      b"",
      reader => {
        let header = reader.read_until("\n").unwrap_or("")
        guard !header.is_empty() &&
          header.length() <= 4096 &&
          (@json.from_json(@json.parse(header)) : ReadResponse).ok else {
          raise Unavailable
        }
        let mut remaining = length
        while remaining > 0 {
          let chunk = @async.with_timeout(30000, () => {
            reader.read_some(max_len=Int32::min(remaining, 65536))
          })
          guard chunk is Some(bytes) else { raise IntegrityFailure }
          guard bytes.length() <= remaining else { raise IntegrityFailure }
          out.write_bytesview(bytes)
          remaining -= bytes.length()
        }
        Json::null()
      },
    ),
  )
  out.to_bytes()
}
