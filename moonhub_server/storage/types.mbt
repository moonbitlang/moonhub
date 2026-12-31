///|
#derive(ToJson(fields(kind(rename="type"))), FromJson(fields(kind(rename="type"))))
priv struct S3Location {
  kind : String
  bucket : String
  region : String
  prefix : String
  endpoint : String?
  force_path_style : Bool?
}

///|
priv enum Location {
  Local(FilesystemLocation)
  Remote(S3Location)
}

///|
impl ToJson for Location with fn to_json(self) {
  match self {
    Local(fs) => ToJson::to_json(fs)
    Remote(s3) => ToJson::to_json(s3)
  }
}

///|
#derive(ToJson(fields(kind(rename="type"))), FromJson(fields(kind(rename="type"))))
priv struct FilesystemLocation {
  kind : String
  root : String
}

///|
pub suberror StorageError {
  InvalidConfiguration
  InvalidKey
  Unavailable
  IntegrityFailure
}

///|
pub(all) struct ObjectInfo {
  size : Int64
  digest : String
}

///|
pub(all) struct Part {
  key : String
  size : Int64
  digest : String
}

///|
struct Reader {
  input : &@io.BinaryReader
  buffer : FixedArray[Byte]
  timeout_ms : Int32?
  mut remaining : Int64
}

///|
// Each chunk can trigger an authorization query. Keep 64 KiB reads on
// both backends and return a separate byte string that consumers may retain.
fn Reader::Reader(
  input : &@io.BinaryReader,
  size : Int64,
  timeout_ms? : Int32,
) -> Reader {
  {
    input,
    buffer: FixedArray::make(65536, b'\x00'),
    timeout_ms,
    remaining: size,
  }
}

///|
pub async fn Reader::read(self : Reader) -> Bytes? {
  let n = match self.timeout_ms {
    Some(ms) =>
      @async.with_timeout(ms, () => self.input.read_into(self.buffer.mut_view()))
    None => self.input.read_into(self.buffer.mut_view())
  }
  self.remaining -= n.to_int64()
  guard self.remaining >= 0L && (n > 0 || self.remaining == 0L) else {
    raise IntegrityFailure
  }
  if n == 0 {
    None
  } else {
    Some(Bytes::from_array(self.buffer[:n]))
  }
}

///|
// Descriptors contain destinations, never credentials. Persist them with each
// object so changing the default backend does not move or hide existing data.
priv enum Backend {
  Filesystem(String)
  S3
}

///|
struct Store {
  backend : Backend
  descriptor : Location
  node : String
  helper : String
}

///|
pub fn Store::location(self : Store) -> String {
  ToJson::to_json(self.descriptor).stringify()
}

///|
pub fn filesystem(root : String) -> Store raise {
  guard !root.is_empty() && !root.contains("\u0000") else {
    raise InvalidConfiguration
  }
  {
    backend: Filesystem(root),
    descriptor: Local(FilesystemLocation::{ kind: "fs", root, }),
    node: "node",
    helper: "",
  }
}

///|
fn valid_key(key : String) -> Bool {
  !key.is_empty() &&
  key.length() <= 256 &&
  key
  .split("/")
  .all(part => {
    !part.is_empty() &&
    part != "." &&
    part != ".." &&
    part
    .iter()
    .all(c => {
      c.is_ascii_alphabetic() || c.is_ascii_digit() || c == '-' || c == '_'
    })
  })
}

///|
fn object_key(key : String) -> Unit raise {
  guard valid_key(key) && key.split("/").count() == 2 else { raise InvalidKey }
}

///|
fn namespace_key(key : String) -> Unit raise {
  guard valid_key(key) && !key.contains("/") else { raise InvalidKey }
}
