///|
pub struct TreeEntry {
  kind : String
  object_id : String
  name : String
  path_is_utf8 : Bool
}

///|
pub struct CommitInfo {
  hash : String
  subject : String
  author : String
  committer : String?
  date : String
}
