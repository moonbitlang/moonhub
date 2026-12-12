///|
pub(all) struct RepositoryDetails {
  repo : RepoId
  visibility : String
  state : String
  default_branch : String?
  clone_url : String?
}

///|
pub fn valid_repo_path(path : String) -> Bool {
  guard !path.is_empty() && !path.contains("\\") else { return false }
  for segment in path.split("/") {
    guard valid_segment(segment.to_owned()) else { return false }
  }
  true
}

///|
pub fn parse_transport_repo(path : String) -> RepoId raise {
  parse_repo_name(path.strip_suffix(".git").unwrap_or(path[:]))
}

///|
/// Parse an owner/name identity used by APIs and internal commands.
pub fn parse_repo_name(path : StringView) -> RepoId raise {
  let path = path.strip_prefix("/").unwrap_or(path)
  let parts = path.split("/").collect()
  guard parts.length() == 2 else {
    raise BadRequest(message="expected owner/repository")
  }
  let owner = parts[0].to_owned()
  let name = parts[1].to_owned()
  guard !reserved_namespace(owner) else {
    raise BadRequest(
      message="namespace is reserved for system routes: " + owner,
    )
  }
  guard valid_name_key(owner) && !name.is_empty() && name.length() <= 100 else {
    raise BadRequest(message="invalid repository name")
  }
  for i, ch in name {
    let alphanumeric = ch.is_ascii_alphabetic() || ch.is_ascii_digit()
    guard alphanumeric || (i > 0 && (ch == '-' || ch == '_' || ch == '.')) else {
      raise BadRequest(message="invalid repository name")
    }
  }
  { owner, name, }
}
