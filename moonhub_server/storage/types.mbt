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
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct PresignedRequest {
  url : String
  headers : Map[String, String]
  expires_in : Int32
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct ObjectHead {
  size : Int64
  sha256 : String?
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
  next : async () -> Bytes?
}

///|
pub async fn Reader::read(self : Reader) -> Bytes? {
  (self.next)()
}

///|
pub fn Reader::from_fn(next : async () -> Bytes?) -> Reader {
  { next, }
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
  pool : S3BridgePool?
}

///|
pub fn Store::location(self : Store) -> String {
  ToJson::to_json(self.descriptor).stringify()
}

///|
pub fn Store::is_s3(self : Store) -> Bool {
  self.backend is S3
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
    pool: None,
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
