///|
#derive(Eq, Debug)
pub struct TreeEntry {
  mode : String
  kind : String
  object_id : String
  name : String
  path_is_utf8 : Bool
}

///|
pub fn TreeEntry::is_symlink(self : TreeEntry) -> Bool {
  self.mode == "120000" && self.kind == "blob"
}

///|
#derive(Eq, Debug)
pub(all) enum ResolvedSymlink {
  File(String, TreeEntry)
  Directory(String)
  Broken(String)
}

///|
pub struct CommitInfo {
  hash : String
  subject : String
  author : String
  committer : String?
  date : String
}
