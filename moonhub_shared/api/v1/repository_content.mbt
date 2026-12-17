///|
#derive(Eq, Debug)
pub struct GitObjectId(String)

///|
pub fn GitObjectId::parse(s : String) -> GitObjectId raise Failure {
  guard (s.length() == 40 || s.length() == 64) &&
    s.iter().all(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) else {
    raise Failure::Failure("invalid Git object ID")
  }
  GitObjectId(s)
}

///|
pub impl @json.FromJson for GitObjectId with fn from_json(json, path) {
  GitObjectId::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid Git object ID")
  }
}

///|
pub fn CommitId::parse(s : String) -> CommitId raise Failure {
  CommitId(GitObjectId::parse(s))
}

///|
pub impl ToJson for GitObjectId with fn to_json(self) {
  Json::string(self.0)
}

///|
#derive(Eq, Debug)
pub struct CommitId(GitObjectId)

///|
pub impl @json.FromJson for CommitId with fn from_json(json, path) {
  CommitId(@json.FromJson::from_json(json, path))
}

///|
pub impl ToJson for CommitId with fn to_json(self) {
  ToJson::to_json(self.0)
}

///|
#derive(Eq, Debug)
pub(all) enum TreeEntryKind {
  Blob
  Tree
  Commit
}

///|
pub impl ToJson for TreeEntryKind with fn to_json(self) {
  match self {
    Blob => Json::string("blob")
    Tree => Json::string("tree")
    Commit => Json::string("commit")
  }
}

///|
pub fn TreeEntryKind::parse(value : String) -> TreeEntryKind raise Failure {
  match value {
    "blob" => Blob
    "tree" => Tree
    "commit" => Commit
    _ => raise Failure::Failure("invalid TreeEntryKind")
  }
}

///|
pub impl @json.FromJson for TreeEntryKind with fn from_json(json, path) {
  TreeEntryKind::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid TreeEntryKind")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum FileEncoding {
  Utf8
  Base64
}

///|
pub impl ToJson for FileEncoding with fn to_json(self) {
  match self {
    Utf8 => Json::string("utf-8")
    Base64 => Json::string("base64")
  }
}

///|
pub fn FileEncoding::parse(value : String) -> FileEncoding raise Failure {
  match value {
    "utf-8" => Utf8
    "base64" => Base64
    _ => raise Failure::Failure("invalid FileEncoding")
  }
}

///|
pub impl @json.FromJson for FileEncoding with fn from_json(json, path) {
  FileEncoding::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid FileEncoding")
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct Branch {
  name : String
  sha : CommitId
}

///|
pub(all) struct TreeEntry {
  name : String
  kind : TreeEntryKind
  sha : GitObjectId
}

///|
#derive(ToJson, FromJson)
pub(all) struct RepositoryFile {
  path : String
  sha : CommitId
  size : Count
  encoding : FileEncoding
  content : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct CommitSummary {
  sha : CommitId
  subject : String
  author : String
  date : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct RepositoryTree {
  sha : Nullable[CommitId]
  path : String
  items : Array[TreeEntry]
  has_more : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct CommitPage {
  sha : Nullable[CommitId]
  items : Array[CommitSummary]
  has_more : Bool
}

///|
pub impl ToJson for TreeEntry with fn to_json(self) {
  {
    "name": self.name,
    "type": ToJson::to_json(self.kind),
    "sha": ToJson::to_json(self.sha),
  }
}

///|
pub impl @json.FromJson for TreeEntry with fn from_json(json, path) {
  guard json is { "name": String(name), "type": kind, "sha": sha, .. } else {
    raise @json.JsonDecodeError((path, "invalid tree entry"))
  }
  {
    name,
    kind: @json.FromJson::from_json(kind, path),
    sha: @json.FromJson::from_json(sha, path),
  }
}
